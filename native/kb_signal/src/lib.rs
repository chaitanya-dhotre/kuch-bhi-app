//! kuch bhi's Signal library (signal-protocol.md §1). Stateless: every call takes the records
//! it needs as bytes and returns the changed records; Dart stores them.
//!
//! Calling convention: `kb_<name>(in_ptr, in_len, out_ptr*, out_len*) -> i32`, and
//! `kb_free(ptr, len)` frees an output.
//! - A buffer is a run of fields: a 4-byte little-endian length, then that many bytes.
//! - Whole numbers are 4-byte (u32) or 8-byte (u64) little-endian fields.
//! - A list is one field: a 4-byte little-endian count, then that many fields.
//! - A pair or triple (inside a list, or an optional triple) is one field holding a run of fields.
//! - An absent optional field is a zero-length field. A yes/no is a 1-byte field.
//!
//! Codes: 0 ok; -1 bad input; -2 untrusted identity; -3 duplicate; -4 invalid prekey;
//! -5 no session; -6 no sender key; -7 bad signature on a bundle; -8 invalid message; -99 panic.
//!
//! Nothing here logs: no logger is installed, so libsignal's `log` calls go nowhere.

use std::panic::{AssertUnwindSafe, catch_unwind};

use libsignal_protocol::SignalProtocolError as E;

pub mod group;
pub mod keys;
pub mod session;

pub const OK: i32 = 0;
pub const BAD_INPUT: i32 = -1;
pub const UNTRUSTED: i32 = -2;
pub const DUPLICATE: i32 = -3;
pub const INVALID_PREKEY: i32 = -4;
pub const NO_SESSION: i32 = -5;
pub const NO_SENDER_KEY: i32 = -6;
pub const BAD_SIGNATURE: i32 = -7;
pub const INVALID_MESSAGE: i32 = -8;
pub const PANIC: i32 = -99;

/// A failure code from the table above.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Code(pub i32);

pub type R<T> = Result<T, Code>;

pub fn bad<T>(_: T) -> Code {
    Code(BAD_INPUT)
}

impl From<E> for Code {
    fn from(e: E) -> Self {
        Code(match e {
            E::UntrustedIdentity(_) => UNTRUSTED,
            E::DuplicatedMessage(..) => DUPLICATE,
            E::InvalidPreKeyId | E::InvalidSignedPreKeyId | E::InvalidKyberPreKeyId => INVALID_PREKEY,
            E::SessionNotFound(_) => NO_SESSION,
            E::NoSenderKeyState { .. } => NO_SENDER_KEY,
            E::SignatureValidationFailed => BAD_SIGNATURE,
            _ => INVALID_MESSAGE,
        })
    }
}

// ── Fields ──

/// Reads a run of fields; every read checks the length (-1 when wrong).
pub struct In<'a>(&'a [u8]);

impl<'a> In<'a> {
    pub fn new(b: &'a [u8]) -> Self {
        Self(b)
    }

    pub fn field(&mut self) -> R<&'a [u8]> {
        let (len, rest) = self.0.split_first_chunk::<4>().ok_or(Code(BAD_INPUT))?;
        let len = u32::from_le_bytes(*len) as usize;
        if rest.len() < len {
            return Err(Code(BAD_INPUT));
        }
        let (f, rest) = rest.split_at(len);
        self.0 = rest;
        Ok(f)
    }

    pub fn fixed<const N: usize>(&mut self) -> R<[u8; N]> {
        self.field()?.try_into().map_err(bad)
    }

    pub fn u32(&mut self) -> R<u32> {
        Ok(u32::from_le_bytes(self.fixed()?))
    }

    pub fn u64(&mut self) -> R<u64> {
        Ok(u64::from_le_bytes(self.fixed()?))
    }

    pub fn byte(&mut self) -> R<u8> {
        Ok(self.fixed::<1>()?[0])
    }

    /// A zero-length field reads as None.
    pub fn opt(&mut self) -> R<Option<&'a [u8]>> {
        let f = self.field()?;
        Ok(if f.is_empty() { None } else { Some(f) })
    }

    /// A list field: its elements, each still raw (a pair is read with `In::new(elem)`).
    pub fn list(&mut self) -> R<Vec<&'a [u8]>> {
        let mut l = In(self.field()?);
        let n = l.u32_raw()?;
        let out = (0..n).map(|_| l.field()).collect::<R<Vec<_>>>()?;
        l.end()?;
        Ok(out)
    }

    fn u32_raw(&mut self) -> R<u32> {
        let (n, rest) = self.0.split_first_chunk::<4>().ok_or(Code(BAD_INPUT))?;
        self.0 = rest;
        Ok(u32::from_le_bytes(*n))
    }

    /// Every field was read: trailing bytes are bad input.
    pub fn end(&self) -> R<()> {
        if self.0.is_empty() { Ok(()) } else { Err(Code(BAD_INPUT)) }
    }
}

/// Writes a run of fields.
#[derive(Default)]
pub struct Out(pub Vec<u8>);

impl Out {
    pub fn field(mut self, f: &[u8]) -> Self {
        self.0.extend_from_slice(&(f.len() as u32).to_le_bytes());
        self.0.extend_from_slice(f);
        self
    }

    pub fn u32(self, v: u32) -> Self {
        self.field(&v.to_le_bytes())
    }

    pub fn u64(self, v: u64) -> Self {
        self.field(&v.to_le_bytes())
    }

    pub fn opt(self, f: Option<&[u8]>) -> Self {
        self.field(f.unwrap_or_default())
    }

    pub fn list<T: AsRef<[u8]>>(self, items: &[T]) -> Self {
        let mut l = (items.len() as u32).to_le_bytes().to_vec();
        for i in items {
            l.extend_from_slice(&(i.as_ref().len() as u32).to_le_bytes());
            l.extend_from_slice(i.as_ref());
        }
        self.field(&l)
    }
}

// ── The C boundary ──

/// Runs `f` on the input; a panic becomes -99 instead of unwinding across the boundary (S7).
///
/// # Safety
/// `inp` points to `len` readable bytes (or is null with `len` 0); `out` and `out_len` are writable.
unsafe fn call(
    inp: *const u8,
    len: usize,
    out: *mut *mut u8,
    out_len: *mut usize,
    f: fn(In) -> R<Out>,
) -> i32 {
    if out.is_null() || out_len.is_null() || (inp.is_null() && len != 0) {
        return BAD_INPUT;
    }
    let input: &[u8] = if len == 0 { &[] } else { unsafe { std::slice::from_raw_parts(inp, len) } };
    let r = catch_unwind(AssertUnwindSafe(|| f(In::new(input))));
    match r {
        Ok(Ok(o)) => {
            let b = o.0.into_boxed_slice();
            unsafe {
                *out_len = b.len();
                *out = Box::into_raw(b) as *mut u8;
            }
            OK
        }
        Ok(Err(Code(c))) => c,
        Err(_) => PANIC,
    }
}

macro_rules! export {
    ($($name:ident => $f:path),* $(,)?) => {$(
        /// # Safety
        /// See the calling convention at the top of this file.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $name(inp: *const u8, len: usize, out: *mut *mut u8, out_len: *mut usize) -> i32 {
            unsafe { call(inp, len, out, out_len, $f) }
        }
    )*};
}

export! {
    kb_identity_new => session::identity_new,
    kb_prekeys_new => session::prekeys_new,
    kb_session_start => session::session_start,
    kb_session_encrypt => session::session_encrypt,
    kb_session_decrypt => session::session_decrypt,
    kb_decryption_error => session::decryption_error,
    kb_sender_key_new => group::sender_key_new,
    kb_sender_key_dist => group::sender_key_dist,
    kb_sender_key_take => group::sender_key_take,
    kb_group_encrypt => group::group_encrypt,
    kb_group_decrypt => group::group_decrypt,
    kb_xeddsa_sign => keys::xeddsa_sign,
    kb_xeddsa_verify => keys::xeddsa_verify,
    kb_recovery_derive => keys::recovery_derive,
    kb_reset_sign => keys::reset_sign,
    kb_reset_verify => keys::reset_verify,
    kb_xwing_seal => keys::xwing_seal,
    kb_xwing_open => keys::xwing_open,
}

#[cfg(feature = "test-hooks")]
fn test_panic(_: In) -> R<Out> {
    panic!("kb_test_panic")
}

#[cfg(feature = "test-hooks")]
export! { kb_test_panic => test_panic }

/// Frees an output buffer returned by any `kb_` call.
///
/// # Safety
/// `ptr` and `len` are exactly an `out_ptr`/`out_len` pair from one call, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kb_free(ptr: *mut u8, len: usize) {
    if !ptr.is_null() {
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)) });
    }
}

/// Calls one export the way Dart does; for the Rust tests.
pub fn invoke(
    f: unsafe extern "C" fn(*const u8, usize, *mut *mut u8, *mut usize) -> i32,
    input: &[u8],
) -> Result<Vec<u8>, i32> {
    let (mut p, mut n) = (std::ptr::null_mut(), 0usize);
    let c = unsafe { f(input.as_ptr(), input.len(), &mut p, &mut n) };
    if c != OK {
        return Err(c);
    }
    let v = unsafe { std::slice::from_raw_parts(p, n) }.to_vec();
    unsafe { kb_free(p, n) };
    Ok(v)
}
