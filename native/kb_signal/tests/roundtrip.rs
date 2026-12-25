//! The spike's checks as tests: 1:1 and group round trips, S6 (replays), S7 (panics), codes.
mod common;
use common::*;

const DIST: [u8; 16] = *b"0123456789abcdef";

#[test]
fn one_to_one_round_trip_and_codes() {
    let (a, b) = (Party::new("alice00000000aa"), Party::new("bob000000000bbb"));
    let s = a.start(&b);
    let (t, m1, a_s) = a.encrypt(&b, &s, b"first");
    assert_eq!(t, 3, "a first message is a PreKey message");

    let d = b.decrypt(&a, None, None, &[], 3, &m1).unwrap();
    assert_eq!(d[0], b"first");
    assert!(!d[2].is_empty(), "a first message yields a seen base key");
    assert_eq!(d[3], a.public, "the peer identity key comes back");
    let (b_s, seen) = (d[1].clone(), d[2].clone());

    // S6 (b): replay with the session kept is a duplicate.
    assert_eq!(b.decrypt(&a, Some(&a.public), Some(&b_s), &[seen.clone()], 3, &m1).unwrap_err(), DUPLICATE);
    // S6 (c): after a reinstall with the same prekeys and no session, the seen set refuses it.
    assert_eq!(b.decrypt(&a, Some(&a.public), None, &[seen.clone()], 3, &m1).unwrap_err(), INVALID_PREKEY);
    // The same replay without the seen set is accepted: this is why Dart persists it.
    assert!(b.decrypt(&a, Some(&a.public), None, &[], 3, &m1).is_ok());

    // A reply, then a normal message back.
    let (t, r, _) = b.encrypt(&a, &b_s, b"yo");
    assert_eq!(t, 2);
    let d = a.decrypt(&b, Some(&b.public), Some(&a_s), &[], 2, &r).unwrap();
    assert_eq!(d[0], b"yo");
    assert!(d[2].is_empty(), "a normal message adds no seen entry");

    // Untrusted identity: a first message from a key that isn't the pinned one.
    let c = Party::new("carol0000000ccc");
    assert_eq!(b.decrypt(&a, Some(&c.public), None, &[], 3, &m1).unwrap_err(), UNTRUSTED);
    // No session for a normal message.
    assert_eq!(a.decrypt(&b, Some(&b.public), None, &[], 2, &r).unwrap_err(), NO_SESSION);
    // Unknown prekey: the first message reaches a phone that no longer holds those prekeys.
    let o = Out::default().field(&b.pair).u32(b.reg).field(a.uid.as_bytes()).field(&[]).field(&[])
        .list::<Vec<u8>>(&[]).list::<Vec<u8>>(&[]).field(&[3]).field(&m1);
    assert_eq!(call(kb_session_decrypt, o).unwrap_err(), INVALID_PREKEY);
    // The same ids with other keys don't open it.
    let other = Party { pair: b.pair.clone(), reg: b.reg, public: b.public.clone(), ..Party::new("bob000000000bbb") };
    assert_eq!(other.decrypt(&a, None, None, &[], 3, &m1).unwrap_err(), INVALID_MESSAGE);
    // Garbage is an invalid message.
    assert_eq!(b.decrypt(&a, None, Some(&b_s), &[], 2, b"junk").unwrap_err(), INVALID_MESSAGE);
    // Encrypting with no session.
    let o = Out::default().field(&a.pair).u32(a.reg).field(b"bob000000000bbb").field(&b.public).field(&[]).field(b"x");
    assert_eq!(call(kb_session_encrypt, o).unwrap_err(), NO_SESSION);
}

#[test]
fn bad_bundle_signature_is_minus_7() {
    let (a, mut b) = (Party::new("alice00000000aa"), Party::new("bob000000000bbb"));
    b.prekeys[3][10] ^= 1;
    let p = &b.prekeys;
    let r = call(
        kb_session_start,
        Out::default().field(&a.pair).u32(a.reg).field(b"bob000000000bbb").field(&b.public).u32(b.reg)
            .u32(7).field(&p[2]).field(&p[3]).u32(9).field(&p[4]).field(&p[5]).field(&[]),
    );
    assert_eq!(r.unwrap_err(), BAD_SIGNATURE);
}

#[test]
fn a_session_started_on_top_keeps_opening_the_old_one() {
    let (a, b) = (Party::new("alice00000000aa"), Party::new("bob000000000bbb"));
    // Bob starts one that Alice opens; he hasn't heard from her on it yet.
    let (_, m1, b_s) = b.encrypt(&a, &b.start(&a), b"d1");
    let d = a.decrypt(&b, Some(&b.public), None, &[], 3, &m1).unwrap();
    let (a_old, seen) = (d[1].clone(), d[2].clone());

    let a_new = a.start_on(&b, Some(&a_old));
    let (t, m2, _) = a.encrypt(&b, &a_new, b"hand-over");
    assert_eq!(t, 3, "a first message, to the prekeys Bob has now");
    assert_eq!(b.decrypt(&a, Some(&a.public), Some(&b_s), &[], 3, &m2).unwrap()[0], b"hand-over");
    // Bob's next one, still on his own session.
    let (_, m3, _) = b.encrypt(&a, &b_s, b"d2");
    let d = a.decrypt(&b, Some(&b.public), Some(&a_new), &[seen.clone()], 3, &m3).unwrap();
    assert_eq!(d[0], b"d2");
    // Without the old record it is refused: its base key was already seen.
    let r = a.decrypt(&b, Some(&b.public), Some(&a.start(&b)), &[seen], 3, &m3);
    assert_eq!(r.unwrap_err(), INVALID_PREKEY);
}

#[test]
fn decryption_error_builds_a_resend_request() {
    let (a, b) = (Party::new("alice00000000aa"), Party::new("bob000000000bbb"));
    let (_, m1, _) = a.encrypt(&b, &a.start(&b), b"first");
    let o = ok(kb_decryption_error, Out::default().field(&m1).field(&[3]).u64(1_765_000_000_000));
    assert!(!o[0].is_empty());
    assert_eq!(call(kb_decryption_error, Out::default().field(&m1).field(&[9]).u64(0)).unwrap_err(), BAD_INPUT);
}

#[test]
fn group_round_trip_and_codes() {
    let k = ok(kb_sender_key_new, Out::default().field(b"alice00000000aa").field(&DIST));
    let (a_rec, skdm) = (k[0].clone(), k[1].clone());
    let b_rec = ok(kb_sender_key_take, Out::default().field(b"alice00000000aa").field(&DIST).field(&skdm)).remove(0);
    let e = ok(kb_group_encrypt, Out::default().field(b"alice00000000aa").field(&DIST).field(&a_rec).field(b"hello group"));
    let d = ok(kb_group_decrypt, Out::default().field(b"alice00000000aa").field(&b_rec).field(&e[0]));
    assert_eq!(d[0], b"hello group");
    // Replay against the advanced record is a duplicate.
    let r = call(kb_group_decrypt, Out::default().field(b"alice00000000aa").field(&d[1]).field(&e[0]));
    assert_eq!(r.unwrap_err(), DUPLICATE);
    // No sender key.
    let r = call(kb_group_decrypt, Out::default().field(b"alice00000000aa").field(&[]).field(&e[0]));
    assert_eq!(r.unwrap_err(), NO_SENDER_KEY);
    // A distribution message for another distribution id.
    let r = call(kb_sender_key_take, Out::default().field(b"alice00000000aa").field(&[7u8; 16]).field(&skdm));
    assert_eq!(r.unwrap_err(), INVALID_MESSAGE);
}

#[test]
fn distribution_of_an_advanced_record_opens_only_later_messages() {
    let k = ok(kb_sender_key_new, Out::default().field(b"alice00000000aa").field(&DIST));
    let e1 = ok(kb_group_encrypt, Out::default().field(b"alice00000000aa").field(&DIST).field(&k[0]).field(b"before"));
    let skdm = ok(kb_sender_key_dist, Out::default().field(b"alice00000000aa").field(&DIST).field(&e1[1])).remove(0);
    let late = ok(kb_sender_key_take, Out::default().field(b"alice00000000aa").field(&DIST).field(&skdm)).remove(0);
    let e2 = ok(kb_group_encrypt, Out::default().field(b"alice00000000aa").field(&DIST).field(&e1[1]).field(b"after"));
    let d = ok(kb_group_decrypt, Out::default().field(b"alice00000000aa").field(&late).field(&e2[0]));
    assert_eq!(d[0], b"after");
    assert!(call(kb_group_decrypt, Out::default().field(b"alice00000000aa").field(&late).field(&e1[0])).is_err());
}

#[test]
fn bad_input_is_minus_1() {
    // Missing fields, trailing fields, a truncated length, a wrong-length number.
    assert_eq!(call(kb_prekeys_new, Out::default()).unwrap_err(), BAD_INPUT);
    assert_eq!(call(kb_identity_new, Out::default().field(b"x")).unwrap_err(), BAD_INPUT);
    assert_eq!(invoke(kb_identity_new, &[1, 0]).unwrap_err(), BAD_INPUT);
    let pair = ok(kb_identity_new, Out::default()).remove(0);
    assert_eq!(call(kb_prekeys_new, Out::default().field(&pair).field(&[1, 2]).u32(1).u64(1)).unwrap_err(), BAD_INPUT);
    assert_eq!(call(kb_prekeys_new, Out::default().field(b"not a pair").u32(1).u32(1).u64(1)).unwrap_err(), BAD_INPUT);
}

#[cfg(feature = "test-hooks")]
#[test]
fn panics_come_back_as_minus_99() {
    assert_eq!(invoke(kb_test_panic, &[]).unwrap_err(), PANIC);
    // The process keeps working after a panic.
    assert!(invoke(kb_identity_new, &[]).is_ok());
}

#[test]
fn xeddsa_with_the_identity_key_and_the_old_raw_key() {
    let id = ok(kb_identity_new, Out::default());
    let sig = ok(kb_xeddsa_sign, Out::default().field(&id[0]).field(b"msg")).remove(0);
    assert_eq!(sig.len(), 64);
    let yes = |k: &[u8], m: &[u8], s: &[u8]| ok(kb_xeddsa_verify, Out::default().field(k).field(m).field(s))[0][0];
    assert_eq!(yes(&id[2], b"msg", &sig), 1);
    assert_eq!(yes(&id[2], b"msh", &sig), 0);
    // RFC 7748 §6.1 Alice: the old raw X25519 key, verified with its raw 32-byte public key.
    let raw = hex::decode("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a").unwrap();
    let raw_pub = hex::decode("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a").unwrap();
    let sig = ok(kb_xeddsa_sign, Out::default().field(&raw).field(b"old")).remove(0);
    assert_eq!(yes(&raw_pub, b"old", &sig), 1);
    assert_eq!(yes(&raw_pub, b"old", &[0u8; 64]), 0);
}

#[test]
fn xwing_seal_and_open() {
    let (rk, uid) = (b"7KQ2M9XHMA4BCDEFGHJKMNPQR", b"abc123def456ghi");
    let pubk = ok(kb_recovery_derive, Out::default().field(rk).field(uid)).remove(0);
    assert_eq!(pubk.len(), 1216);
    let seal = |p: &[u8], ad: &[u8]| ok(kb_xwing_seal, Out::default().field(&pubk).field(p).field(ad)).remove(0);
    let (c1, c2) = (seal(b"chunk one", b"kb-bk-v1|u|e|0"), seal(b"chunk two", b"kb-bk-v1|u|e|1"));
    let pair = |s: &[u8], ad: &[u8]| Out::default().field(s).field(ad).0;
    let open = |k: &[u8], u: &[u8], chunks: &[Vec<u8>]| {
        list(&ok(kb_xwing_open, Out::default().field(k).field(u).list(chunks))[0])
    };
    let got = open(rk, uid, &[pair(&c1, b"kb-bk-v1|u|e|0"), pair(&c2, b"kb-bk-v1|u|e|0"), pair(b"short", b"")]);
    assert_eq!(got, vec![b"chunk one".to_vec(), vec![], vec![]], "wrong associated data and junk don't open");
    assert_eq!(open(b"0000000000000000000000000", uid, &[pair(&c1, b"kb-bk-v1|u|e|0")]), vec![Vec::<u8>::new()]);
    assert_eq!(open(rk, b"someoneelse0000", &[pair(&c1, b"kb-bk-v1|u|e|0")]), vec![Vec::<u8>::new()]);
}
