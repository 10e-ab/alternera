use std::cell::OnceCell;
use std::mem::MaybeUninit;

use serde_json::Value;

use crate::abi;

static NULL: Value = Value::Null;

/// The bytes asked for when the body's size is not known, and the most
/// asked for at a time to find its end.
const CHUNK: usize = 64 * 1024;

/// A message of the exchange: the request or the response.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Side {
    /// The request.
    Request,
    /// The response.
    Response,
}

/// What the step's target takes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    /// A string: a body, a header or a query parameter. Return bytes or text.
    String,
    /// Any JSON value: a variable.
    Value,
}

/// What a call of the step reads: the env JSON the request frame carries,
/// parsed on first use, and the bodies, read through the host only when
/// asked for.
///
/// The env holds `req`, `res` (in a response step), `vars`, `steps`,
/// `input`, `context`, `err`, `own` and `mode`; each message's `body_size`
/// is null when the step holds no body.
pub struct Env<'a> {
    raw: &'a [u8],
    parsed: OnceCell<Value>,
}

impl<'a> Env<'a> {
    pub(crate) fn new(raw: &'a [u8]) -> Self {
        Env {
            raw,
            parsed: OnceCell::new(),
        }
    }

    /// The env as the host sent it, JSON text.
    pub fn raw(&self) -> &'a [u8] {
        self.raw
    }

    /// The whole env, parsed (null if the host sent none).
    pub fn json(&self) -> &Value {
        self.parsed
            .get_or_init(|| serde_json::from_slice(self.raw).unwrap_or(Value::Null))
    }

    /// One key of the env, null when it is absent.
    pub fn get(&self, key: &str) -> &Value {
        self.json().get(key).unwrap_or(&NULL)
    }

    /// The request: `headers` (lower-case names), `query`, `content_type`,
    /// `method`, `path`, `path_params`, `body_size` and the other request facts.
    pub fn req(&self) -> &Value {
        self.get("req")
    }

    /// The response in a response step: `headers`, `content_type`,
    /// `status`, `body_size`. Null in a request step.
    pub fn res(&self) -> &Value {
        self.get("res")
    }

    /// The pipeline's variables.
    pub fn vars(&self) -> &Value {
        self.get("vars")
    }

    /// The outputs of earlier steps.
    pub fn steps(&self) -> &Value {
        self.get("steps")
    }

    /// The pipeline's inputs, when it was called with some.
    pub fn input(&self) -> &Value {
        self.get("input")
    }

    /// The call's context.
    pub fn context(&self) -> &Value {
        self.get("context")
    }

    /// The error being handled, in an error branch.
    pub fn err(&self) -> &Value {
        self.get("err")
    }

    /// The side the step runs on.
    pub fn own(&self) -> Side {
        match self.get("own").as_str() {
            Some("res") => Side::Response,
            _ => Side::Request,
        }
    }

    /// What the step's target takes.
    pub fn mode(&self) -> Mode {
        match self.get("mode").as_str() {
            Some("value") => Mode::Value,
            _ => Mode::String,
        }
    }

    /// The size of a body the step holds, None when it holds none.
    pub fn body_size(&self, side: Side) -> Option<u64> {
        let message = match side {
            Side::Request => self.req(),
            Side::Response => self.res(),
        };
        message.get("body_size").and_then(Value::as_u64)
    }

    /// The step's own body (the request's in a request step, the
    /// response's in a response step), read whole through the host. None
    /// when the step holds no body. Each call reads it again: after a
    /// `pipeline.call`, the body is the callee's.
    pub fn body(&self) -> Option<Vec<u8>> {
        self.read_whole(self.own())
    }

    /// The request body, None when the step holds none (a response step
    /// does not hold it).
    pub fn request_body(&self) -> Option<Vec<u8>> {
        self.read_whole(Side::Request)
    }

    /// The response body, None when the step holds none.
    pub fn response_body(&self) -> Option<Vec<u8>> {
        self.read_whole(Side::Response)
    }

    /// Copies up to `buf.len()` bytes of a body from `offset` into `buf`:
    /// the bytes copied, 0 at the end, None when the step holds no such
    /// body. For reading a body in pieces without holding all of it.
    pub fn read_body(&self, side: Side, offset: u64, buf: &mut [u8]) -> Option<usize> {
        // A &mut [u8] is a valid &mut [MaybeUninit<u8>].
        let buf = unsafe {
            std::slice::from_raw_parts_mut(buf.as_mut_ptr() as *mut MaybeUninit<u8>, buf.len())
        };
        abi::body_read(which(side), offset, buf)
    }

    fn read_whole(&self, side: Side) -> Option<Vec<u8>> {
        // Room for the size the env gives and one byte more, so the read
        // that finds the end needs no more room.
        let hint = self.body_size(side).map_or(CHUNK, |size| size as usize + 1);
        let mut body: Vec<u8> = Vec::with_capacity(hint);
        loop {
            if body.spare_capacity_mut().is_empty() {
                body.reserve(CHUNK);
            }
            let offset = body.len() as u64;
            let spare = body.spare_capacity_mut();
            let read = abi::body_read(which(side), offset, spare)?;
            if read == 0 {
                return Some(body);
            }
            unsafe { body.set_len(body.len() + read) };
        }
    }
}

fn which(side: Side) -> i32 {
    match side {
        Side::Request => 0,
        Side::Response => 1,
    }
}
