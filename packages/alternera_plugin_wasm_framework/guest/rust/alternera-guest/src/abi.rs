//! The interface's raw side: the imports, the buffers the host asks for,
//! the frames, and the bodies of the exports `export!` defines.

use std::alloc::Layout;

use crate::allocator::{allocation_refused, note_refused};
use crate::{Env, Failure, Problem, Reply};

pub(crate) const RETURNED: u8 = 0;
pub(crate) const NOTHING: u8 = 1;
pub(crate) const FAILED: u8 = 2;
pub(crate) const SCRIPT_ERROR: u8 = 3;
pub(crate) const ALLOCATION_REFUSED: u8 = 4;
pub(crate) const INVALID_RESULT: u8 = 5;
pub(crate) const HOST_ERROR: u8 = 6;

pub(crate) const VALUE_JSON: u8 = 1;
pub(crate) const HAS_CONTENT_TYPE: u8 = 2;

#[cfg(target_arch = "wasm32")]
#[link(wasm_import_module = "alternera")]
unsafe extern "C" {
    #[link_name = "host_call"]
    fn alternera_host_call(op: *const u8, op_len: i32, arg: *const u8, arg_len: i32) -> i64;

    #[link_name = "body_read"]
    fn alternera_body_read(which: i32, offset: i64, ptr: *mut u8, len: i32) -> i32;
}

/// What a host call's raw reply was.
#[cfg_attr(not(target_arch = "wasm32"), allow(dead_code))]
pub(crate) enum RawReply {
    /// Byte 0 was 0: the rest is the JSON answer.
    Ok(Vec<u8>),
    /// Byte 0 was 1: the rest is two fields, the type and the message.
    Error(String, String),
    /// The host answered 0: no reply could be given.
    Refused,
}

/// Calls the host operation `op` with its JSON argument.
#[cfg(target_arch = "wasm32")]
pub(crate) fn host_call(op: &str, arg: &[u8]) -> RawReply {
    let packed = unsafe {
        alternera_host_call(op.as_ptr(), op.len() as i32, arg.as_ptr(), arg.len() as i32)
    };
    let ptr = ((packed as u64) >> 32) as u32 as usize as *mut u8;
    let len = packed as u64 as u32 as usize;
    if ptr.is_null() || len == 0 {
        return RawReply::Refused;
    }
    let reply = unsafe { std::slice::from_raw_parts(ptr, len) };
    let raw = if reply[0] == 0 {
        RawReply::Ok(reply[1..].to_vec())
    } else {
        let mut rest = &reply[1..];
        let kind = field(&mut rest).unwrap_or_default();
        let message = field(&mut rest).unwrap_or_default();
        RawReply::Error(
            String::from_utf8_lossy(kind).into_owned(),
            String::from_utf8_lossy(message).into_owned(),
        )
    };
    unsafe { free(ptr) };
    raw
}

#[cfg(not(target_arch = "wasm32"))]
pub(crate) fn host_call(_op: &str, _arg: &[u8]) -> RawReply {
    RawReply::Error(
        "unavailable".into(),
        "host calls reach the proxy only from a WebAssembly module".into(),
    )
}

/// Copies up to `buf.len()` bytes of body `which` (0 the request's, 1 the
/// response's) from `offset`: the bytes copied, 0 at the end, or None when
/// the step holds no such body.
#[cfg(target_arch = "wasm32")]
pub(crate) fn body_read(
    which: i32,
    offset: u64,
    buf: &mut [std::mem::MaybeUninit<u8>],
) -> Option<usize> {
    let len = buf.len().min(i32::MAX as usize) as i32;
    let read =
        unsafe { alternera_body_read(which, offset as i64, buf.as_mut_ptr() as *mut u8, len) };
    if read < 0 { None } else { Some(read as usize) }
}

#[cfg(not(target_arch = "wasm32"))]
pub(crate) fn body_read(
    _which: i32,
    _offset: u64,
    _buf: &mut [std::mem::MaybeUninit<u8>],
) -> Option<usize> {
    None
}

// A buffer the host asks for keeps its size in the 8 bytes before it, so
// it can be freed whatever length the host later says it holds.
const HEADER: usize = 8;

/// `alternera_alloc`: a buffer of `len` bytes, 0 when refused.
pub fn alloc(len: i32) -> i32 {
    let size = (len.max(1) as usize).saturating_add(HEADER);
    let Ok(layout) = Layout::from_size_align(size, HEADER) else {
        note_refused();
        return 0;
    };
    let base = unsafe { std::alloc::alloc(layout) };
    if base.is_null() {
        // The allocator noted the refusal.
        return 0;
    }
    unsafe {
        (base as *mut usize).write(size);
        base.add(HEADER) as usize as i32
    }
}

/// Frees a buffer from [`alloc`].
#[cfg_attr(not(target_arch = "wasm32"), allow(dead_code))]
unsafe fn free(ptr: *mut u8) {
    unsafe {
        let base = ptr.sub(HEADER);
        let size = (base as *const usize).read();
        std::alloc::dealloc(base, Layout::from_size_align_unchecked(size, HEADER));
    }
}

fn field<'a>(rest: &mut &'a [u8]) -> Option<&'a [u8]> {
    if rest.len() < 4 {
        return None;
    }
    let len = u32::from_le_bytes([rest[0], rest[1], rest[2], rest[3]]) as usize;
    if len > rest.len() - 4 {
        return None;
    }
    let value = &rest[4..4 + len];
    *rest = &rest[4 + len..];
    Some(value)
}

fn packed(ptr: *const u8, len: usize) -> i64 {
    (((ptr as usize as u32 as u64) << 32) | len as u32 as u64) as i64
}

/// The reply sent once an allocation was refused, or when even the reply
/// could not be allocated.
static REFUSED_REPLY: [u8; 2 + 4 * 4] = [
    ALLOCATION_REFUSED,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
];

fn refused_reply() -> i64 {
    packed(REFUSED_REPLY.as_ptr(), REFUSED_REPLY.len())
}

/// A reply frame, as the value `alternera_run` returns.
pub(crate) fn frame(status: u8, flags: u8, a: &[u8], b: &[u8], c: &[u8], outputs: &[u8]) -> i64 {
    if allocation_refused() {
        return refused_reply();
    }
    let len = 2 + 16 + a.len() + b.len() + c.len() + outputs.len();
    let mut reply = Vec::new();
    if reply.try_reserve_exact(len).is_err() {
        note_refused();
        return refused_reply();
    }
    reply.push(status);
    reply.push(flags);
    for part in [a, b, c, outputs] {
        reply.extend_from_slice(&(part.len() as u32).to_le_bytes());
        reply.extend_from_slice(part);
    }
    let reply = reply.leak();
    packed(reply.as_ptr(), reply.len())
}

fn guest_bytes<'a>(ptr: i32, len: i32) -> &'a [u8] {
    if ptr == 0 || len <= 0 {
        return &[];
    }
    unsafe { std::slice::from_raw_parts(ptr as u32 as usize as *const u8, len as usize) }
}

fn install_panic_hook() {
    std::panic::set_hook(Box::new(|info| {
        crate::log(&format!("the module panicked: {info}"));
    }));
}

/// `alternera_run`: splits the request frame and calls `run`.
pub fn run(ptr: i32, len: i32, run: fn(&str, &Env) -> Result<Reply, Failure>) -> i64 {
    install_panic_hook();
    let frame = guest_bytes(ptr, len);
    if frame.len() < 4 {
        return Failure::script_error("the request frame is malformed", None).encode();
    }
    let mut rest = frame;
    let Some(source) = field(&mut rest) else {
        return Failure::script_error("the request frame is malformed", None).encode();
    };
    let Ok(source) = std::str::from_utf8(source) else {
        return Failure::script_error("the configuration is not UTF-8 text", None).encode();
    };
    let env = Env::new(rest);
    match run(source, &env) {
        Ok(reply) => reply.encode(),
        Err(failure) => failure.encode(),
    }
}

/// `alternera_check`: calls `check` on the configuration and answers its
/// problems as a JSON array.
pub fn check(ptr: i32, len: i32, check: fn(&str) -> Vec<Problem>) -> i64 {
    install_panic_hook();
    let problems = match std::str::from_utf8(guest_bytes(ptr, len)) {
        Ok(source) => check(source),
        Err(_) => vec![Problem::new("the configuration is not UTF-8 text")],
    };
    let json = serde_json::Value::Array(problems.iter().map(Problem::to_json).collect());
    let Ok(text) = serde_json::to_vec(&json) else {
        return 0;
    };
    let text = text.leak();
    packed(text.as_ptr(), text.len())
}
