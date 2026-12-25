// p2p/src/ffi.rs
//! For Keepnear on a phone: the same orders and answers as the program on a
//! PC, as text. Nothing runs and nothing goes online before [kn_p2p_open].
use std::{
    ffi::{CStr, CString, c_char, c_int},
    panic::catch_unwind,
    slice,
    sync::{Arc, OnceLock},
};

use tokio::runtime::{Builder, Runtime};

use crate::{App, Out, init};

/// kind 0: an answer (JSON), 1: a line for the log. The text is the
/// receiver's now, to be given back with [kn_p2p_free]. Called from any
/// thread.
type Hear = extern "C" fn(kind: c_int, text: *mut c_char);

static RUN: OnceLock<(Runtime, Arc<App>)> = OnceLock::new();

fn text(s: String) -> *mut c_char {
    CString::new(s.replace('\0', " ")).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

/// Its version (not to be freed).
#[unsafe(no_mangle)]
pub extern "C" fn kn_p2p_version() -> *const c_char {
    concat!(env!("CARGO_PKG_VERSION"), "\0").as_ptr().cast()
}

/// Once per run of the app. [secret]: 32 bytes, this phone's lasting
/// identity, kept by Keepnear in the keychain. 0 = ready.
///
/// # Safety
/// [secret] points to 32 readable bytes; [hear] stays callable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kn_p2p_open(secret: *const u8, hear: Hear) -> c_int {
    if secret.is_null() {
        return 1;
    }
    let mut key = [0u8; 32];
    key.copy_from_slice(unsafe { slice::from_raw_parts(secret, 32) });
    catch_unwind(move || {
        if RUN.get().is_some() {
            return 2;
        }
        let Ok(rt) = Builder::new_multi_thread().worker_threads(2).enable_all().build() else {
            return 3;
        };
        init(
            Out { line: Box::new(move |l| hear(0, text(l))), note: Box::new(move |t| hear(1, text(t))) },
            key,
        );
        if RUN.set((rt, App::new())).is_ok() { 0 } else { 2 }
    })
    .unwrap_or(4)
}

/// One order, answered through [Hear]. 0 = taken.
///
/// # Safety
/// [line] is a zero-ended text.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kn_p2p_send(line: *const c_char) -> c_int {
    if line.is_null() {
        return 1;
    }
    let Ok(l) = unsafe { CStr::from_ptr(line) }.to_str().map(str::to_owned) else {
        return 1;
    };
    let Some((rt, app)) = RUN.get() else { return 2 };
    catch_unwind(std::panic::AssertUnwindSafe(|| {
        rt.spawn(app.clone().take(l));
        0
    }))
    .unwrap_or(4)
}

/// # Safety
/// [t] came through [Hear], and only once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kn_p2p_free(t: *mut c_char) {
    if !t.is_null() {
        drop(unsafe { CString::from_raw(t) });
    }
}
