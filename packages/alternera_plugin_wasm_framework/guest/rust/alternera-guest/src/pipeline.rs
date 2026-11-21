//! Calls of the tenant's pipelines, through the pipeline parameters a
//! module declares with [`uses!`](crate::uses!).

use serde_json::{Value, json};

use crate::HostError;
use crate::host::{Named, first, host_call};

/// A pipeline parameter.
pub trait Pipeline {
    /// The parameter's name, as the module declared it.
    fn name(&self) -> &str;
}

impl Pipeline for Named<'_> {
    fn name(&self) -> &str {
        self.0
    }
}

/// Runs the pipeline with `inputs` (a JSON object, `json!({})` for none)
/// and answers its result (true when it has none). The callee's failure is
/// an error of its type. A body the callee changed is the step's own body
/// from then on, as [`Env::body`](crate::Env::body) reads it.
pub fn call(pipeline: impl Pipeline, inputs: &Value) -> Result<Value, HostError> {
    Ok(first(host_call(
        "pipeline.call",
        &json!([pipeline.name(), inputs]),
    )?))
}

/// As [`call`], answering also the exchange after the call: the `req`,
/// `res` and `vars` the step reads from then on (the [`Env`](crate::Env)
/// keeps those of before the call).
pub fn call_with_exchange(
    pipeline: impl Pipeline,
    inputs: &Value,
) -> Result<(Value, Value), HostError> {
    let mut answer = host_call("pipeline.call", &json!([pipeline.name(), inputs]))?.into_iter();
    let result = answer.next().unwrap_or(Value::Null);
    let exchange = answer.next().unwrap_or(Value::Null);
    Ok((result, exchange))
}
