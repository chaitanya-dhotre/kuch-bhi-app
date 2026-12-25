#![allow(dead_code)]
//! Calls the exports the way Dart does: fields in, fields out.
pub use kb_signal::*;

pub type Ffi = unsafe extern "C" fn(*const u8, usize, *mut *mut u8, *mut usize) -> i32;

/// One call; Ok holds the output fields as owned byte vectors.
pub fn call(f: Ffi, input: Out) -> Result<Vec<Vec<u8>>, i32> {
    let out = invoke(f, &input.0)?;
    let mut i = In::new(&out);
    let mut v = vec![];
    while i.end().is_err() {
        v.push(i.field().unwrap().to_vec());
    }
    Ok(v)
}

pub fn ok(f: Ffi, input: Out) -> Vec<Vec<u8>> {
    call(f, input).expect("call failed")
}

pub fn u32le(b: &[u8]) -> u32 {
    u32::from_le_bytes(b.try_into().unwrap())
}

/// The fields inside a list field.
pub fn list(b: &[u8]) -> Vec<Vec<u8>> {
    let mut v = vec![];
    let mut i = In::new(&b[4..]);
    for _ in 0..u32le(&b[..4]) {
        v.push(i.field().unwrap().to_vec());
    }
    v
}

pub struct Party {
    pub pair: Vec<u8>,
    pub reg: u32,
    pub public: Vec<u8>,
    pub uid: &'static str,
    pub prekeys: Vec<Vec<u8>>, // signed record, Kyber record, signed pub, signed sig, Kyber pub, Kyber sig
}

impl Party {
    pub fn new(uid: &'static str) -> Self {
        let id = ok(kb_identity_new, Out::default());
        let prekeys = ok(
            kb_prekeys_new,
            Out::default().field(&id[0]).u32(7).u32(9).u64(1_765_000_000_000),
        );
        Party { pair: id[0].clone(), reg: u32le(&id[1]), public: id[2].clone(), uid, prekeys }
    }

    pub fn start(&self, peer: &Party) -> Vec<u8> {
        self.start_on(peer, None)
    }

    /// A new session on top of `current`.
    pub fn start_on(&self, peer: &Party, current: Option<&[u8]>) -> Vec<u8> {
        let p = &peer.prekeys;
        ok(
            kb_session_start,
            Out::default()
                .field(&self.pair).u32(self.reg).field(peer.uid.as_bytes()).field(&peer.public).u32(peer.reg)
                .u32(7).field(&p[2]).field(&p[3]).u32(9).field(&p[4]).field(&p[5]).opt(current),
        )
        .remove(0)
    }

    /// (type, ciphertext, session)
    pub fn encrypt(&self, peer: &Party, session: &[u8], msg: &[u8]) -> (u8, Vec<u8>, Vec<u8>) {
        let o = ok(
            kb_session_encrypt,
            Out::default().field(&self.pair).u32(self.reg).field(peer.uid.as_bytes()).field(&peer.public)
                .field(session).field(msg),
        );
        (o[0][0], o[1].clone(), o[2].clone())
    }

    /// payload, session, seen entry (or empty), peer identity key
    pub fn decrypt(
        &self,
        peer: &Party,
        pinned: Option<&[u8]>,
        session: Option<&[u8]>,
        seen: &[Vec<u8>],
        kind: u8,
        ct: &[u8],
    ) -> Result<Vec<Vec<u8>>, i32> {
        let pair = Out::default().field(&self.prekeys[0]).field(&self.prekeys[1]).0;
        call(
            kb_session_decrypt,
            Out::default().field(&self.pair).u32(self.reg).field(peer.uid.as_bytes()).opt(pinned).opt(session)
                .list(&[pair]).list(seen).field(&[kind]).field(ct),
        )
    }
}
