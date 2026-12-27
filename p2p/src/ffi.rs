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

/// Android: the app's context, before [kn_p2p_open] (the system's DNS and
/// networks are only told to Java). Java: Direct.init.
#[cfg(target_os = "android")]
mod android {
    use std::sync::Once;

    use jni::{
        JNIEnv,
        objects::{JClass, JObject},
        sys::jboolean,
    };

    static ONCE: Once = Once::new();

    #[unsafe(no_mangle)]
    pub extern "system" fn Java_io_github_lixuedenon_keepnear_Direct_init(env: JNIEnv, _c: JClass, app: JObject) -> jboolean {
        let (Ok(vm), Ok(kept)) = (env.get_java_vm(), env.new_global_ref(&app)) else { return 0 };
        ONCE.call_once(|| {
            let raw = kept.as_obj().as_raw();
            // Valid until the process ends.
            std::mem::forget(kept);
            unsafe { iroh::dns::install_android_jni_context(vm.get_java_vm_pointer().cast(), raw.cast()) };
        });
        1
    }

    /// The trial app: comes up, reaches [peer] and gets 4 MB back through
    /// it, as Keepnear would; what came of it as text.
    #[cfg(feature = "trial")]
    #[unsafe(no_mangle)]
    pub extern "system" fn Java_io_github_lixuedenon_keepnear_Direct_trial<'a>(
        mut env: JNIEnv<'a>,
        _c: JClass<'a>,
        peer: jni::objects::JString<'a>,
    ) -> jni::objects::JString<'a> {
        let peer: String = env.get_string(&peer).map(Into::into).unwrap_or_default();
        let said = trial::run(&peer).unwrap_or_else(|e| format!("FAILED {e:#}"));
        env.new_string(said).unwrap()
    }

    #[cfg(feature = "trial")]
    mod trial {
        use std::{
            ffi::{CStr, CString, c_char, c_int},
            io::{Read, Write},
            net::TcpStream,
            sync::{Mutex, mpsc},
            time::Duration,
        };

        use anyhow::{Context, Result, bail};
        use serde_json::Value;

        static TO: Mutex<Option<mpsc::Sender<(c_int, String)>>> = Mutex::new(None);

        extern "C" fn hear(kind: c_int, t: *mut c_char) {
            let s = unsafe { CStr::from_ptr(t) }.to_string_lossy().into_owned();
            unsafe { super::super::kn_p2p_free(t) };
            if let Some(o) = TO.lock().unwrap().as_ref() {
                let _ = o.send((kind, s));
            }
        }

        pub fn run(peer: &str) -> Result<String> {
            let (tx, rx) = mpsc::channel();
            *TO.lock().unwrap() = Some(tx);
            let mut notes = Vec::new();
            let mut ask = |line: String| -> Result<Value> {
                let l = CString::new(line)?;
                if unsafe { super::super::kn_p2p_send(l.as_ptr()) } != 0 {
                    bail!("not taken");
                }
                loop {
                    let (kind, t) = rx.recv_timeout(Duration::from_secs(40)).context("no answer")?;
                    if kind != 0 {
                        notes.push(t);
                        continue;
                    }
                    let v: Value = serde_json::from_str(&t)?;
                    if v["id"].is_null() {
                        continue;
                    }
                    if v["ok"] != true {
                        bail!("{} [{}]", v["error"], notes.join(" | "));
                    }
                    return Ok(v);
                }
            };
            let secret = [7u8; 32];
            let r = unsafe { super::super::kn_p2p_open(secret.as_ptr(), hear) };
            if r != 0 {
                bail!("open {r}");
            }
            let up = ask(r#"{"id":1,"op":"start"}"#.into())?;
            if up["online"] != true {
                bail!("not online");
            }
            let mut out = String::new();
            for round in 0..2 {
                let c = ask(format!(r#"{{"id":{},"op":"connect","peer":"{peer}"}}"#, 10 + round))?;
                let mut s = TcpStream::connect(("127.0.0.1", up["port"].as_u64().unwrap_or(0) as u16))?;
                s.set_read_timeout(Some(Duration::from_secs(30)))?;
                s.write_all(format!("KNP2P {} {peer}\n", up["key"].as_str().unwrap_or("")).as_bytes())?;
                let data: Vec<u8> = (0..4 << 20).map(|i: u32| (i.wrapping_mul(2654435761) >> 24) as u8).collect();
                let mut w = s.try_clone()?;
                let d = data.clone();
                let send = std::thread::spawn(move || w.write_all(&d));
                let mut back = vec![0u8; data.len()];
                s.read_exact(&mut back)?;
                send.join().ok().context("sending")??;
                if back != data {
                    bail!("came back different");
                }
                out += &format!("direct to {} in {} ms; ", c["address"], c["ms"]);
                // As after a change of network, then all once more; and
                // switched off and on again.
                ask(r#"{"id":20,"op":"network"}"#.into())?;
                if round == 0 {
                    ask(r#"{"id":21,"op":"off"}"#.into())?;
                    ask(r#"{"id":22,"op":"start"}"#.into())?;
                }
            }
            Ok(format!("OK {out}[{}]", notes.join(" | ")))
        }
    }
}
