use serde_json::{Map, Value};

use crate::HostError;
use crate::abi::{
    self, FAILED, HAS_CONTENT_TYPE, HOST_ERROR, INVALID_RESULT, NOTHING, RETURNED, SCRIPT_ERROR,
    VALUE_JSON,
};

/// What `run` returns when it succeeds: a value for the step's target, or
/// nothing, with the named outputs it sets.
#[derive(Clone, Debug, Default)]
pub struct Reply {
    value: Returned,
    content_type: Option<String>,
    outputs: Map<String, Value>,
}

#[derive(Clone, Debug, Default)]
enum Returned {
    #[default]
    Nothing,
    Bytes(Vec<u8>),
    Json(Value),
}

impl Reply {
    /// Nothing returned: the step skips its target.
    pub fn nothing() -> Self {
        Reply::default()
    }

    /// Raw bytes, for a string target (a body, a header, a query parameter).
    /// Returning the step's own body unchanged writes nothing.
    pub fn bytes(bytes: impl Into<Vec<u8>>) -> Self {
        Reply {
            value: Returned::Bytes(bytes.into()),
            ..Reply::default()
        }
    }

    /// Text, as [`Reply::bytes`].
    pub fn text(text: impl Into<String>) -> Self {
        Reply::bytes(text.into().into_bytes())
    }

    /// A JSON value, for a target that takes any value (a variable); a
    /// string target refuses anything but a string.
    pub fn json(value: Value) -> Self {
        Reply {
            value: Returned::Json(value),
            ..Reply::default()
        }
    }

    /// The content type of the value: beside a whole body, it sets the
    /// message's `Content-Type`.
    pub fn content_type(mut self, content_type: impl Into<String>) -> Self {
        self.content_type = Some(content_type.into());
        self
    }

    /// Sets the named output `name`, which later steps read.
    pub fn output(mut self, name: impl Into<String>, value: Value) -> Self {
        self.outputs.insert(name.into(), value);
        self
    }

    pub(crate) fn encode(self) -> i64 {
        let outputs = outputs(&self.outputs);
        let content_type = self.content_type.as_deref().unwrap_or("").as_bytes();
        let type_flag = if self.content_type.is_some() {
            HAS_CONTENT_TYPE
        } else {
            0
        };
        match self.value {
            Returned::Nothing => abi::frame(NOTHING, 0, b"", b"", b"", &outputs),
            Returned::Bytes(bytes) => {
                abi::frame(RETURNED, type_flag, &bytes, content_type, b"", &outputs)
            }
            Returned::Json(value) => match serde_json::to_vec(&value) {
                Ok(json) => abi::frame(
                    RETURNED,
                    VALUE_JSON | type_flag,
                    &json,
                    content_type,
                    b"",
                    &outputs,
                ),
                Err(error) => Failure::invalid_result(error.to_string()).encode(),
            },
        }
    }
}

/// Why `run` did not return a value: a failure on purpose, a script error,
/// an unusable result, or a host error the module did not handle.
#[derive(Clone, Debug)]
pub struct Failure {
    kind: FailureKind,
    outputs: Map<String, Value>,
}

#[derive(Clone, Debug)]
enum FailureKind {
    Fail {
        kind: String,
        message: String,
        status: Option<u16>,
    },
    ScriptError {
        message: String,
        line: Option<u32>,
    },
    InvalidResult(String),
    Host(HostError),
}

/// Fails the step on purpose with an error of type `kind`, and the HTTP
/// `status` its answer takes, if any.
pub fn fail(kind: impl Into<String>, message: impl Into<String>, status: Option<u16>) -> Failure {
    Failure::new(FailureKind::Fail {
        kind: kind.into(),
        message: message.into(),
        status,
    })
}

impl Failure {
    fn new(kind: FailureKind) -> Self {
        Failure {
            kind,
            outputs: Map::new(),
        }
    }

    /// [`fail`].
    pub fn fail(kind: impl Into<String>, message: impl Into<String>, status: Option<u16>) -> Self {
        fail(kind, message, status)
    }

    /// A script error, at a line of the configuration when there is one:
    /// the step fails with `script_error`.
    pub fn script_error(message: impl Into<String>, line: Option<u32>) -> Self {
        Failure::new(FailureKind::ScriptError {
            message: message.into(),
            line,
        })
    }

    /// A result the step cannot use: it fails with `invalid_result`.
    pub fn invalid_result(message: impl Into<String>) -> Self {
        Failure::new(FailureKind::InvalidResult(message.into()))
    }

    /// Sets the named output `name`, as [`Reply::output`].
    pub fn output(mut self, name: impl Into<String>, value: Value) -> Self {
        self.outputs.insert(name.into(), value);
        self
    }

    pub(crate) fn encode(self) -> i64 {
        let outputs = outputs(&self.outputs);
        match self.kind {
            FailureKind::Fail {
                kind,
                message,
                status,
            } => {
                let status = status.map(|s| s.to_string()).unwrap_or_default();
                abi::frame(
                    FAILED,
                    0,
                    kind.as_bytes(),
                    message.as_bytes(),
                    status.as_bytes(),
                    &outputs,
                )
            }
            FailureKind::ScriptError { message, line } => {
                let line = line.map(|l| l.to_string()).unwrap_or_default();
                abi::frame(
                    SCRIPT_ERROR,
                    0,
                    message.as_bytes(),
                    line.as_bytes(),
                    b"",
                    &outputs,
                )
            }
            FailureKind::InvalidResult(message) => {
                abi::frame(INVALID_RESULT, 0, message.as_bytes(), b"", b"", &outputs)
            }
            FailureKind::Host(error) => abi::frame(
                HOST_ERROR,
                0,
                error.kind.as_bytes(),
                error.message.as_bytes(),
                b"",
                &outputs,
            ),
        }
    }
}

/// A host error `?` passes up: the step fails with the error's type.
impl From<HostError> for Failure {
    fn from(error: HostError) -> Self {
        Failure::new(FailureKind::Host(error))
    }
}

fn outputs(outputs: &Map<String, Value>) -> Vec<u8> {
    if outputs.is_empty() {
        Vec::new()
    } else {
        // A map of JSON values always serialises.
        serde_json::to_vec(outputs).unwrap_or_default()
    }
}

/// A problem `check` finds in the configuration, at a line (from 1) when
/// it has one.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Problem {
    /// The line of the configuration, from 1.
    pub line: Option<u32>,
    /// What is wrong, in a sentence.
    pub message: String,
}

impl Problem {
    /// A problem of the whole configuration.
    pub fn new(message: impl Into<String>) -> Self {
        Problem {
            line: None,
            message: message.into(),
        }
    }

    /// A problem at `line` (from 1).
    pub fn at(line: u32, message: impl Into<String>) -> Self {
        Problem {
            line: Some(line),
            message: message.into(),
        }
    }

    pub(crate) fn to_json(&self) -> Value {
        serde_json::json!({"line": self.line, "message": self.message})
    }
}
