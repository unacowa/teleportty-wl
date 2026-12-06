//! The cryptography of a shared workspace, for teleportty (Zig) to link:
//! the key that belongs to a workspace UUID, and events sealed with it and
//! opened again. Nothing here talks to anybody or keeps anything.
//!
//! The UUID is the capability: a Nostr key pair is derived from it, and
//! what is shared is NIP-44 encrypted to that key and kept as NIP-78
//! addressable events (kind 30078), as the earlier teleportty does.
//!
//! Strings go in as NUL-terminated UTF-8. Strings that come out belong to
//! this library: give each back with `tn_free`.

use std::ffi::{c_char, CStr, CString};

use hkdf::Hkdf;
use nostr::nips::nip44;
use nostr::prelude::*;
use sha2::Sha256;
use uuid::Uuid;

unsafe fn text<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        return None;
    }
    CStr::from_ptr(p).to_str().ok()
}

fn give(s: String) -> *mut c_char {
    CString::new(s).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

/// The keys of the workspace UUID (HKDF-SHA256; retried with a counter in
/// the astronomically unlikely case the output is not a valid secp256k1
/// scalar). Null if UUID is not one. To be given back with `tn_keys_free`.
#[no_mangle]
pub unsafe extern "C" fn tn_keys(uuid: *const c_char) -> *mut Keys {
    let Some(uuid) = text(uuid).and_then(|u| Uuid::parse_str(u).ok()) else {
        return std::ptr::null_mut();
    };
    let hk = Hkdf::<Sha256>::new(Some(b"teleportty/v1"), uuid.as_bytes());
    let keys = (0u8..=255).find_map(|counter| {
        let mut okm = [0u8; 32];
        hk.expand(&[b"nostr-secret-key".as_slice(), &[counter]].concat(), &mut okm).ok()?;
        SecretKey::from_slice(&okm).ok().map(Keys::new)
    });
    keys.map_or(std::ptr::null_mut(), |k| Box::into_raw(Box::new(k)))
}

#[no_mangle]
pub unsafe extern "C" fn tn_keys_free(keys: *mut Keys) {
    if !keys.is_null() {
        drop(Box::from_raw(keys));
    }
}

/// The public key, as the 64 hex digits relays know it by.
#[no_mangle]
pub unsafe extern "C" fn tn_pubkey(keys: *const Keys) -> *mut c_char {
    give((*keys).public_key().to_hex())
}

/// The document JSON as a signed event with d-tag D, made at unix time AT
/// (0: now): the event as JSON, ready to be sent to a relay. Null on failure.
#[no_mangle]
pub unsafe extern "C" fn tn_seal(keys: *const Keys, d: *const c_char, json: *const c_char, at: u64) -> *mut c_char {
    let keys = &*keys;
    let (Some(d), Some(json)) = (text(d), text(json)) else { return std::ptr::null_mut() };
    // (never 0: a relay would take that for a very old event)
    let at = if at == 0 { Timestamp::now() } else { Timestamp::from(at) };
    let event = nip44::encrypt(keys.secret_key(), &keys.public_key(), json, nip44::Version::V2)
        .ok()
        .and_then(|content| {
            EventBuilder::new(Kind::ApplicationSpecificData, content)
                .tag(Tag::identifier(d))
                .custom_created_at(at)
                .finalize(keys)
                .ok()
        });
    event.map_or(std::ptr::null_mut(), |e| give(e.as_json()))
}

/// Open an event a relay sent (as JSON): if it is one of ours, signed with
/// this key, the document it holds; its d-tag goes to D (of D_CAP bytes,
/// NUL-terminated) and its time to AT. Null for anything else.
#[no_mangle]
pub unsafe extern "C" fn tn_open(
    keys: *const Keys,
    event: *const c_char,
    d: *mut c_char,
    d_cap: usize,
    at: *mut u64,
) -> *mut c_char {
    let keys = &*keys;
    let Some(event) = text(event).and_then(|e| Event::from_json(e).ok()) else {
        return std::ptr::null_mut();
    };
    if event.pubkey != keys.public_key() || event.verify().is_err() {
        return std::ptr::null_mut();
    }
    let Some(tag) = event.tags.identifier() else { return std::ptr::null_mut() };
    let bytes = tag.as_bytes();
    if bytes.len() + 1 > d_cap || bytes.contains(&0) {
        return std::ptr::null_mut();
    }
    let Ok(json) = nip44::decrypt(keys.secret_key(), &keys.public_key(), &event.content) else {
        return std::ptr::null_mut();
    };
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), d as *mut u8, bytes.len());
    *d.add(bytes.len()) = 0;
    *at = event.created_at.as_secs();
    give(json)
}

#[no_mangle]
pub unsafe extern "C" fn tn_free(s: *mut c_char) {
    if !s.is_null() {
        drop(CString::from_raw(s));
    }
}
