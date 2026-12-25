//! 1:1 sessions: identity keys, prekeys, PQXDH start, the triple ratchet, resend requests.
//! Each call fills libsignal's in-memory stores from the input and returns the changed records.

use std::collections::{HashMap, HashSet};
use std::time::SystemTime;

use async_trait::async_trait;
use futures::executor::block_on;
use libsignal_protocol::SignalProtocolError as E;
use libsignal_protocol::*;
use rand::Rng;

use crate::{BAD_INPUT, Code, INVALID_MESSAGE, INVALID_PREKEY, In, NO_SESSION, Out, R, bad};

pub(crate) fn dev() -> DeviceId {
    DeviceId::new(1).expect("1 is a valid device id")
}

/// A user id as a libsignal address. PocketBase ids aren't Signal service ids, so libsignal
/// leaves the address out of the message MAC; the two identity keys in the MAC bind the pair.
pub(crate) fn addr(f: &[u8]) -> R<ProtocolAddress> {
    let name = std::str::from_utf8(f).map_err(bad)?;
    if name.is_empty() {
        return Err(Code(BAD_INPUT));
    }
    Ok(ProtocolAddress::new(name.to_owned(), dev()))
}

/// This phone's own address. Only libsignal's address checks read it, and they skip non-service ids.
fn local() -> ProtocolAddress {
    ProtocolAddress::new("self".to_owned(), dev())
}

pub(crate) fn identity_pair(f: &[u8]) -> R<IdentityKeyPair> {
    IdentityKeyPair::try_from(f).map_err(bad)
}

fn identity_key(f: &[u8]) -> R<IdentityKey> {
    IdentityKey::decode(f).map_err(bad)
}

/// The identity store holds only the one key Dart pinned for this peer (trust stays in Dart).
fn identities(pair: IdentityKeyPair, reg: u32, peer: &ProtocolAddress, pinned: Option<IdentityKey>) -> R<InMemIdentityKeyStore> {
    let mut s = InMemIdentityKeyStore::new(pair, reg);
    if let Some(k) = pinned {
        block_on(s.save_identity(peer, &k))?;
    }
    Ok(s)
}

fn sessions(peer: &ProtocolAddress, record: Option<&[u8]>) -> R<InMemSessionStore> {
    let mut s = InMemSessionStore::new();
    if let Some(r) = record {
        block_on(s.store_session(peer, &SessionRecord::deserialize(r).map_err(bad)?))?;
    }
    Ok(s)
}

fn saved_session(s: &InMemSessionStore, peer: &ProtocolAddress) -> R<Vec<u8>> {
    Ok(block_on(s.load_session(peer))?.ok_or(Code(NO_SESSION))?.serialize()?)
}

pub fn identity_new(i: In) -> R<Out> {
    i.end()?;
    let mut rng = rand::rng();
    let pair = IdentityKeyPair::generate(&mut rng);
    let reg: u32 = rng.random_range(1..16380);
    // The public key too: Dart never parses records, and it pins and publishes this one.
    Ok(Out::default().field(&pair.serialize()).u32(reg).field(&pair.identity_key().serialize()))
}

pub fn prekeys_new(mut i: In) -> R<Out> {
    let pair = identity_pair(i.field()?)?;
    let (signed_id, kyber_id, now) = (i.u32()?, i.u32()?, i.u64()?);
    i.end()?;
    let mut rng = rand::rng();
    let spk_pair = KeyPair::generate(&mut rng);
    let sig = pair
        .private_key()
        .calculate_signature(&spk_pair.public_key.serialize(), &mut rng)
        .map_err(bad)?;
    let spk = SignedPreKeyRecord::new(signed_id.into(), Timestamp::from_epoch_millis(now), &spk_pair, &sig);
    let kpk = KyberPreKeyRecord::generate(kem::KeyType::Kyber1024, kyber_id.into(), pair.private_key())?;
    Ok(Out::default()
        .field(&spk.serialize()?)
        .field(&kpk.serialize()?)
        .field(&spk.public_key()?.serialize())
        .field(&spk.signature()?)
        .field(&kpk.public_key()?.serialize())
        .field(&kpk.signature()?))
}

/// With `current` (the peer's session record so far) the new session starts on top of it: libsignal
/// archives the one in use, so messages the peer still sends on it open.
pub fn session_start(mut i: In) -> R<Out> {
    let pair = identity_pair(i.field()?)?;
    let reg = i.u32()?;
    let peer = addr(i.field()?)?;
    let pinned = identity_key(i.field()?)?;
    let peer_reg = i.u32()?;
    let signed_id = i.u32()?;
    let signed_pub = PublicKey::deserialize(i.field()?).map_err(bad)?;
    let signed_sig = i.field()?.to_vec();
    let kyber_id = i.u32()?;
    let kyber_pub = kem::PublicKey::deserialize(i.field()?).map_err(bad)?;
    let kyber_sig = i.field()?.to_vec();
    let current = i.opt()?;
    i.end()?;
    let bundle = PreKeyBundle::new(
        peer_reg,
        dev(),
        None,
        signed_id.into(),
        signed_pub,
        signed_sig,
        kyber_id.into(),
        kyber_pub,
        kyber_sig,
        pinned,
    )
    .map_err(bad)?;
    let mut ids = identities(pair, reg, &peer, Some(pinned))?;
    let mut ss = sessions(&peer, current)?;
    block_on(initiate_session(&peer, &local(), &mut ss, &mut ids, &bundle, SystemTime::now(), &mut rand::rng()))?;
    Ok(Out::default().field(&saved_session(&ss, &peer)?))
}

pub fn session_encrypt(mut i: In) -> R<Out> {
    let pair = identity_pair(i.field()?)?;
    let reg = i.u32()?;
    let peer = addr(i.field()?)?;
    let pinned = identity_key(i.field()?)?;
    let record = i.opt()?;
    let payload = i.field()?;
    i.end()?;
    let mut ids = identities(pair, reg, &peer, Some(pinned))?;
    let mut ss = sessions(&peer, record)?;
    let m = block_on(message_encrypt(payload, &peer, &local(), &mut ss, &mut ids, SystemTime::now(), &mut rand::rng()))?;
    Ok(Out::default()
        .field(&[m.message_type() as u8])
        .field(m.serialize())
        .field(&saved_session(&ss, &peer)?))
}

/// The Kyber prekey store, with the seen-base-key set Dart keeps in `sig_seen_base_keys` (S6):
/// a first message whose base key was already accepted is refused, even after a reinstall.
#[derive(Default)]
struct KyberStore {
    records: HashMap<u32, KyberPreKeyRecord>,
    seen: HashSet<(u32, u32, Vec<u8>)>,
    new_seen: Option<(u32, u32, Vec<u8>)>,
    reused: bool,
}

#[async_trait(?Send)]
impl KyberPreKeyStore for KyberStore {
    async fn get_kyber_pre_key(&self, id: KyberPreKeyId) -> libsignal_protocol::error::Result<KyberPreKeyRecord> {
        self.records.get(&id.into()).cloned().ok_or(E::InvalidKyberPreKeyId)
    }

    async fn save_kyber_pre_key(&mut self, id: KyberPreKeyId, r: &KyberPreKeyRecord) -> libsignal_protocol::error::Result<()> {
        self.records.insert(id.into(), r.clone());
        Ok(())
    }

    async fn mark_kyber_pre_key_used(
        &mut self,
        kyber_id: KyberPreKeyId,
        signed_id: SignedPreKeyId,
        base_key: &PublicKey,
    ) -> libsignal_protocol::error::Result<()> {
        let entry = (kyber_id.into(), signed_id.into(), base_key.serialize().to_vec());
        if self.seen.contains(&entry) {
            self.reused = true;
            return Err(E::InvalidMessage(CiphertextMessageType::PreKey, "reused base key".to_owned()));
        }
        self.new_seen = Some(entry);
        Ok(())
    }
}

pub fn session_decrypt(mut i: In) -> R<Out> {
    let pair = identity_pair(i.field()?)?;
    let reg = i.u32()?;
    let peer = addr(i.field()?)?;
    let pinned = i.opt()?.map(identity_key).transpose()?;
    let record = i.opt()?;
    let prekeys = i.list()?;
    let seen = i.list()?;
    let kind = i.byte()?;
    let ct = i.field()?;
    i.end()?;

    let mut signed = InMemSignedPreKeyStore::new();
    let mut kyber = KyberStore::default();
    for p in prekeys {
        let mut p = In::new(p);
        let s = SignedPreKeyRecord::deserialize(p.field()?).map_err(bad)?;
        let k = KyberPreKeyRecord::deserialize(p.field()?).map_err(bad)?;
        p.end()?;
        block_on(signed.save_signed_pre_key(s.id().map_err(bad)?, &s))?;
        kyber.records.insert(k.id().map_err(bad)?.into(), k);
    }
    for t in seen {
        let mut t = In::new(t);
        kyber.seen.insert((t.u32()?, t.u32()?, t.field()?.to_vec()));
        t.end()?;
    }
    let msg = match kind {
        3 => CiphertextMessage::PreKeySignalMessage(ct.try_into().map_err(|_| Code(INVALID_MESSAGE))?),
        2 => CiphertextMessage::SignalMessage(ct.try_into().map_err(|_| Code(INVALID_MESSAGE))?),
        _ => return Err(Code(BAD_INPUT)),
    };

    let mut ids = identities(pair, reg, &peer, pinned)?;
    let mut ss = sessions(&peer, record)?;
    let r = block_on(message_decrypt(
        &msg,
        &peer,
        &local(),
        &mut ss,
        &mut ids,
        &mut InMemPreKeyStore::new(),
        &signed,
        &mut kyber,
        &mut rand::rng(),
    ));
    if kyber.reused {
        return Err(Code(INVALID_PREKEY));
    }
    let payload = r?;
    let rec = block_on(ss.load_session(&peer))?.ok_or(Code(NO_SESSION))?;
    let peer_key = match block_on(ids.get_identity(&peer))? {
        Some(k) => k.serialize().to_vec(),
        None => rec.remote_identity_key_bytes()?.ok_or(Code(INVALID_MESSAGE))?,
    };
    let seen_out = kyber.new_seen.map(|(k, s, b)| Out::default().u32(k).u32(s).field(&b).0);
    Ok(Out::default()
        .field(&payload)
        .field(&rec.serialize()?)
        .opt(seen_out.as_deref())
        .field(&peer_key))
}

pub fn decryption_error(mut i: In) -> R<Out> {
    let ct = i.field()?;
    let kind = match i.byte()? {
        2 => CiphertextMessageType::Whisper,
        3 => CiphertextMessageType::PreKey,
        7 => CiphertextMessageType::SenderKey,
        _ => return Err(Code(BAD_INPUT)),
    };
    let t = i.u64()?;
    i.end()?;
    let m = DecryptionErrorMessage::for_original(ct, kind, Timestamp::from_epoch_millis(t), 1)?;
    Ok(Out::default().field(m.serialized()))
}
