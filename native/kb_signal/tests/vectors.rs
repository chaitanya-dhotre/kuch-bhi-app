//! Fixed vectors: the recovery derivation, one chunk, and tweetnacl-js 1.0.3 Ed25519.
//! `KB_WRITE_VECTORS=1 cargo test --test vectors write_vectors -- --ignored` made
//! recovery.json and chunk.json once; ed25519.json comes from tool/make_ed25519_vectors.js.
mod common;
use common::*;
use serde_json::{Value, json};

const DIR: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/vectors");

fn read(name: &str) -> Value {
    serde_json::from_str(&std::fs::read_to_string(format!("{DIR}/{name}")).unwrap()).unwrap()
}

fn h(v: &Value) -> Vec<u8> {
    hex::decode(v.as_str().unwrap()).unwrap()
}

fn s(v: &Value) -> &[u8] {
    v.as_str().unwrap().as_bytes()
}

const RECOVERY: [(&str, &str); 2] = [("7KQ2M9XHMA4BCDEFGHJKMNPQR", "abc123def456ghi"), ("0000000000000000000000000", "zzzzzzzzzzzzzzz")];

#[test]
#[ignore]
fn write_vectors() {
    if std::env::var("KB_WRITE_VECTORS").is_err() {
        return;
    }
    let rec: Vec<Value> = RECOVERY
        .iter()
        .map(|(rk, uid)| {
            let o = ok(kb_recovery_derive, Out::default().field(rk.as_bytes()).field(uid.as_bytes()));
            json!({"rk": rk, "uid": uid, "xwing_pub": hex::encode(&o[0]), "reset_pub": hex::encode(&o[1])})
        })
        .collect();
    std::fs::write(format!("{DIR}/recovery.json"), serde_json::to_string_pretty(&rec).unwrap() + "\n").unwrap();
    let (rk, uid) = RECOVERY[0];
    let pubk = ok(kb_recovery_derive, Out::default().field(rk.as_bytes()).field(uid.as_bytes())).remove(0);
    let plain = br#"{"v":1,"entries":[{"t":"floor","chat":"c1","scheme":1,"first_at":1765000000000}]}"#;
    let ad = format!("kb-bk-v1|{uid}|ep1|0");
    let (r, n) = ([0x42u8; 64], [0x24u8; 12]);
    let sealed = keys::seal_with(&pubk, plain, ad.as_bytes(), r, n).unwrap();
    let chunk = json!({"rk": rk, "uid": uid, "ad": ad, "plain": String::from_utf8(plain.to_vec()).unwrap(),
        "rand64": hex::encode(r), "nonce": hex::encode(n), "sealed": hex::encode(sealed)});
    std::fs::write(format!("{DIR}/chunk.json"), serde_json::to_string_pretty(&chunk).unwrap() + "\n").unwrap();
}

#[test]
fn recovery_derivation_matches() {
    let v = read("recovery.json");
    for e in v.as_array().unwrap() {
        let o = ok(kb_recovery_derive, Out::default().field(s(&e["rk"])).field(s(&e["uid"])));
        assert_eq!(o[0], h(&e["xwing_pub"]));
        assert_eq!(o[1], h(&e["reset_pub"]));
    }
}

#[test]
fn chunk_opens_and_reseals_the_same() {
    let c = read("chunk.json");
    let sealed = h(&c["sealed"]);
    let pair = Out::default().field(&sealed).field(s(&c["ad"])).0;
    let o = ok(kb_xwing_open, Out::default().field(s(&c["rk"])).field(s(&c["uid"])).list(&[pair]));
    assert_eq!(list(&o[0]), vec![s(&c["plain"]).to_vec()]);
    let pubk = ok(kb_recovery_derive, Out::default().field(s(&c["rk"])).field(s(&c["uid"]))).remove(0);
    let again = keys::seal_with(
        &pubk,
        s(&c["plain"]),
        s(&c["ad"]),
        h(&c["rand64"]).try_into().unwrap(),
        h(&c["nonce"]).try_into().unwrap(),
    )
    .unwrap();
    assert_eq!(again, sealed);
}

#[test]
fn ed25519_matches_tweetnacl() {
    let v = read("ed25519.json");
    let verify = |p: &[u8], m: &[u8], sg: &[u8]| ok(kb_reset_verify, Out::default().field(p).field(m).field(sg))[0][0];
    for e in v["plain"].as_array().unwrap() {
        assert_eq!(verify(&h(&e["pub"]), &h(&e["msg"]), &h(&e["sig"])), 1);
    }
    for e in v["reset"].as_array().unwrap() {
        let (rk, uid, msg) = (s(&e["rk"]), s(&e["uid"]), h(&e["msg"]));
        let sig = ok(kb_reset_sign, Out::default().field(rk).field(uid).field(&msg)).remove(0);
        assert_eq!(sig, h(&e["sig"]), "reset_sign gives tweetnacl's signature");
        let pubk = ok(kb_recovery_derive, Out::default().field(rk).field(uid)).remove(1);
        assert_eq!(pubk, h(&e["pub"]));
        assert_eq!(verify(&pubk, &msg, &sig), 1);
        let mut bad = sig.clone();
        bad[0] ^= 1;
        assert_eq!(verify(&pubk, &msg, &bad), 0);
    }
}
