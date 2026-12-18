//! Keys from the recovery key (signal-protocol.md §5), the backup chunk seal (§6), Ed25519
//! reset signatures and XEdDSA. Seeds stay in here: only public keys and signatures leave.

use ed25519_dalek::{Signer, SigningKey, VerifyingKey};
use hkdf::Hkdf;
use libsignal_protocol::{PrivateKey, PublicKey};
use rand::RngCore;
use sha2::Sha256;
use signal_crypto::{Aes256GcmDecryption, Aes256GcmEncryption};
use x_wing::{Decapsulate, Decapsulator, KeyExport};

use crate::session::identity_pair;
use crate::{BAD_INPUT, Code, In, Out, R, bad};

const XWING_INFO: &[u8] = b"kuchbhi backup x-wing v1";
const RESET_INFO: &[u8] = b"kuchbhi reset ed25519 v1";
const CHUNK_INFO: &[u8] = b"kuchbhi backup chunk v1";
const CT: usize = x_wing::CIPHERTEXT_SIZE; // 1,120
const NONCE: usize = 12;
const TAG: usize = 16;

fn hkdf32(salt: &[u8], ikm: &[u8], info: &[u8]) -> [u8; 32] {
    let mut out = [0u8; 32];
    Hkdf::<Sha256>::new(Some(salt), ikm)
        .expand(info, &mut out)
        .expect("32 bytes is a valid HKDF-SHA256 length");
    out
}

/// HKDF-SHA256 of the canonical recovery key, salt `kuchbhi-rk-v3|<user id>`.
fn seed(rk: &[u8], uid: &[u8], info: &[u8]) -> R<[u8; 32]> {
    if rk.is_empty() || uid.is_empty() {
        return Err(Code(BAD_INPUT));
    }
    let salt = [b"kuchbhi-rk-v3|", uid].concat();
    Ok(hkdf32(&salt, rk, info))
}

fn xwing_key(rk: &[u8], uid: &[u8]) -> R<x_wing::DecapsulationKey> {
    Ok(x_wing::DecapsulationKey::from(seed(rk, uid, XWING_INFO)?))
}

fn reset_key(rk: &[u8], uid: &[u8]) -> R<SigningKey> {
    Ok(SigningKey::from_bytes(&seed(rk, uid, RESET_INFO)?))
}

fn yes_no(b: bool) -> Out {
    Out::default().field(&[b as u8])
}

pub fn recovery_derive(mut i: In) -> R<Out> {
    let (rk, uid) = (i.field()?, i.field()?);
    i.end()?;
    let xwing = xwing_key(rk, uid)?.encapsulation_key().to_bytes();
    let reset = reset_key(rk, uid)?.verifying_key().to_bytes();
    Ok(Out::default().field(&xwing).field(&reset))
}

pub fn reset_sign(mut i: In) -> R<Out> {
    let (rk, uid, msg) = (i.field()?, i.field()?, i.field()?);
    i.end()?;
    Ok(Out::default().field(&reset_key(rk, uid)?.sign(msg).to_bytes()))
}

pub fn reset_verify(mut i: In) -> R<Out> {
    let key = VerifyingKey::from_bytes(&i.fixed()?).map_err(bad)?;
    let (msg, sig) = (i.field()?, i.field()?);
    i.end()?;
    let ok = <[u8; 64]>::try_from(sig)
        .map(|s| key.verify_strict(msg, &ed25519_dalek::Signature::from_bytes(&s)).is_ok())
        .unwrap_or(false);
    Ok(yes_no(ok))
}

/// A 32-byte field is the old raw X25519 key; anything else is a libsignal identity key pair.
pub fn xeddsa_sign(mut i: In) -> R<Out> {
    let key = i.field()?;
    let msg = i.field()?;
    i.end()?;
    let private = if key.len() == 32 {
        PrivateKey::deserialize(key).map_err(bad)?
    } else {
        *identity_pair(key)?.private_key()
    };
    let sig = private.calculate_signature(msg, &mut rand::rng()).map_err(bad)?;
    Ok(Out::default().field(&sig))
}

/// A 32-byte key is a raw X25519 public key (the old pin); 33 bytes is libsignal's form.
pub fn xeddsa_verify(mut i: In) -> R<Out> {
    let key = i.field()?;
    let (msg, sig) = (i.field()?, i.field()?);
    i.end()?;
    let public = if key.len() == 32 {
        PublicKey::from_djb_public_key_bytes(key)
    } else {
        PublicKey::deserialize(key)
    }
    .map_err(bad)?;
    Ok(yes_no(public.verify_signature(msg, sig)))
}

/// The chunk seal with given randomness: X-Wing ciphertext ‖ nonce ‖ AES-256-GCM(plaintext) ‖ tag.
/// Public for the fixed test vector; the export draws both from the OS.
pub fn seal_with(public: &[u8], plain: &[u8], ad: &[u8], rand64: [u8; 64], nonce: [u8; NONCE]) -> R<Vec<u8>> {
    let ek = x_wing::EncapsulationKey::try_from(public).map_err(bad)?;
    let (ct, ss) = ek.encapsulate_deterministic(&rand64.into());
    let key = hkdf32(&[], ss.as_slice(), CHUNK_INFO);
    let mut enc = Aes256GcmEncryption::new(&key, &nonce, ad).map_err(bad)?;
    let mut body = plain.to_vec();
    enc.encrypt(&mut body);
    Ok([ct.as_slice(), &nonce, &body, &enc.compute_tag()].concat())
}

pub fn xwing_seal(mut i: In) -> R<Out> {
    let (public, plain, ad) = (i.field()?, i.field()?, i.field()?);
    i.end()?;
    let mut rng = rand::rng();
    let (mut r, mut n) = ([0u8; 64], [0u8; NONCE]);
    rng.fill_bytes(&mut r);
    rng.fill_bytes(&mut n);
    Ok(Out::default().field(&seal_with(public, plain, ad, r, n)?))
}

fn open_one(dk: &x_wing::DecapsulationKey, sealed: &[u8], ad: &[u8]) -> Option<Vec<u8>> {
    if sealed.len() < CT + NONCE + TAG {
        return None;
    }
    let (ct, rest) = sealed.split_at(CT);
    let (nonce, rest) = rest.split_at(NONCE);
    let (body, tag) = rest.split_at(rest.len() - TAG);
    let ss = dk.decapsulate_slice(ct).ok()?;
    let key = hkdf32(&[], ss.as_slice(), CHUNK_INFO);
    let mut dec = Aes256GcmDecryption::new(&key, nonce, ad).ok()?;
    let mut out = body.to_vec();
    dec.decrypt(&mut out);
    dec.verify_tag(tag).ok()?;
    Some(out)
}

pub fn xwing_open(mut i: In) -> R<Out> {
    let (rk, uid) = (i.field()?, i.field()?);
    let chunks = i.list()?;
    i.end()?;
    let dk = xwing_key(rk, uid)?;
    let mut out = Vec::with_capacity(chunks.len());
    for c in chunks {
        let mut c = In::new(c);
        let (sealed, ad) = (c.field()?, c.field()?);
        c.end()?;
        out.push(open_one(&dk, sealed, ad).unwrap_or_default());
    }
    Ok(Out::default().list(&out))
}
