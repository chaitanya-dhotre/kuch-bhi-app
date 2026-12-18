//! Sender keys for groups. A call holds one sender-key record: the one Dart passes in.

use async_trait::async_trait;
use futures::executor::block_on;
use libsignal_protocol::*;

use crate::session::addr;
use crate::{Code, INVALID_MESSAGE, In, NO_SENDER_KEY, Out, R, bad};

/// A store of exactly one record, whatever the (sender, distribution id) asked for.
#[derive(Default)]
struct One(Option<SenderKeyRecord>);

#[async_trait(?Send)]
impl SenderKeyStore for One {
    async fn store_sender_key(&mut self, _: &ProtocolAddress, _: uuid::Uuid, r: &SenderKeyRecord) -> error::Result<()> {
        self.0 = Some(r.clone());
        Ok(())
    }

    async fn load_sender_key(&mut self, _: &ProtocolAddress, _: uuid::Uuid) -> error::Result<Option<SenderKeyRecord>> {
        Ok(self.0.clone())
    }
}

impl One {
    fn load(r: Option<&[u8]>) -> R<Self> {
        Ok(Self(r.map(SenderKeyRecord::deserialize).transpose().map_err(bad)?))
    }

    fn bytes(&self) -> R<Vec<u8>> {
        Ok(self.0.as_ref().ok_or(Code(NO_SENDER_KEY))?.serialize()?)
    }
}

fn dist(i: &mut In) -> R<uuid::Uuid> {
    Ok(uuid::Uuid::from_bytes(i.fixed()?))
}

pub fn sender_key_new(mut i: In) -> R<Out> {
    let me = addr(i.field()?)?;
    let d = dist(&mut i)?;
    i.end()?;
    let mut s = One::default();
    let skdm = block_on(create_sender_key_distribution_message(&me, d, &mut s, &mut rand::rng()))?;
    Ok(Out::default().field(&s.bytes()?).field(skdm.serialized()))
}

/// The distribution message for an own record that already exists, at its
/// current iteration (a new member of the same generation, P5 hand-over).
pub fn sender_key_dist(mut i: In) -> R<Out> {
    let me = addr(i.field()?)?;
    let d = dist(&mut i)?;
    let mut s = One::load(Some(i.field()?))?;
    i.end()?;
    let skdm = block_on(create_sender_key_distribution_message(&me, d, &mut s, &mut rand::rng()))?;
    Ok(Out::default().field(skdm.serialized()))
}

pub fn sender_key_take(mut i: In) -> R<Out> {
    let sender = addr(i.field()?)?;
    let d = dist(&mut i)?;
    let skdm = SenderKeyDistributionMessage::try_from(i.field()?).map_err(|_| Code(INVALID_MESSAGE))?;
    i.end()?;
    if skdm.distribution_id()? != d {
        return Err(Code(INVALID_MESSAGE));
    }
    let mut s = One::default();
    block_on(process_sender_key_distribution_message(&sender, &skdm, &mut s))?;
    Ok(Out::default().field(&s.bytes()?))
}

pub fn group_encrypt(mut i: In) -> R<Out> {
    let me = addr(i.field()?)?;
    let d = dist(&mut i)?;
    let mut s = One::load(i.opt()?)?;
    let payload = i.field()?;
    i.end()?;
    let m = block_on(libsignal_protocol::group_encrypt(&mut s, &me, d, payload, &mut rand::rng()))?;
    Ok(Out::default().field(m.serialized()).field(&s.bytes()?))
}

pub fn group_decrypt(mut i: In) -> R<Out> {
    let sender = addr(i.field()?)?;
    let mut s = One::load(i.opt()?)?;
    let ct = i.field()?;
    i.end()?;
    let payload = block_on(libsignal_protocol::group_decrypt(ct, &mut s, &sender))?;
    Ok(Out::default().field(&payload).field(&s.bytes()?))
}
