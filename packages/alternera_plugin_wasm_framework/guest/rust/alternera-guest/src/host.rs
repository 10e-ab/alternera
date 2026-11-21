use std::fmt;

use serde_json::Value;

use crate::abi::{self, RawReply};
use crate::allocator::note_refused;

/// A host call that failed: its type (`store_unavailable`,
/// `unresolved_variable`, a callee's error type...) and message. Pass it up
/// with `?` to fail the step with that type, or handle it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HostError {
    /// The error's type.
    pub kind: String,
    /// What went wrong.
    pub message: String,
}

impl fmt::Display for HostError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.kind, self.message)
    }
}

impl std::error::Error for HostError {}

impl HostError {
    fn new(kind: &str, message: impl Into<String>) -> Self {
        HostError {
            kind: kind.into(),
            message: message.into(),
        }
    }
}

/// A parameter by its name as a text, for every kind and operation: the
/// typed handles of [`uses!`](crate::uses!) are checked when the module
/// builds, a `Named` only by the host when it runs, which refuses a name
/// or an operation the module did not declare.
#[derive(Clone, Copy, Debug)]
pub struct Named<'a>(pub &'a str);

/// Calls the host operation `op` (`store.get`, `pipeline.call`, ...) with
/// its arguments, a JSON array, and answers its answer, a JSON array (the
/// table in the framework's `HostCalls`). The first argument of every
/// operation but `log` is the module's own parameter name.
///
/// When the host could not give its reply (no room for it in the module's
/// memory, or past the call's deadline) the error's type is `refused` and
/// the call ends as a refused allocation.
pub fn host_call(op: &str, args: &Value) -> Result<Vec<Value>, HostError> {
    let arg = serde_json::to_vec(args)
        .map_err(|error| HostError::new("invalid_argument", error.to_string()))?;
    match abi::host_call(op, &arg) {
        RawReply::Ok(answer) => match serde_json::from_slice(&answer) {
            Ok(Value::Array(values)) => Ok(values),
            Ok(other) => Ok(vec![other]),
            Err(error) => Err(HostError::new(
                "invalid_answer",
                format!("{op}: the host's answer is not JSON: {error}"),
            )),
        },
        RawReply::Error(kind, message) => Err(HostError { kind, message }),
        RawReply::Refused => {
            note_refused();
            Err(HostError::new(
                "refused",
                format!("{op}: the host's reply could not be held"),
            ))
        }
    }
}

/// Writes `message` to the proxy's log at info, with the tenant, pipeline
/// and step (cut to 1,024 bytes, at most 50 lines a call). Always allowed;
/// a failure to log is ignored.
pub fn log(message: &str) {
    let _ = host_call("log", &Value::Array(vec![Value::String(message.into())]));
}

/// The first value of an answer, null when it has none.
pub(crate) fn first(mut values: Vec<Value>) -> Value {
    if values.is_empty() {
        Value::Null
    } else {
        values.swap_remove(0)
    }
}
