//! The tenant's variables and secrets, through the parameters a module
//! declares with [`uses!`](crate::uses!).

use serde_json::{Value, json};

use crate::HostError;
use crate::host::{Named, first, host_call};

/// A tenant variable parameter.
pub trait Variable {
    /// The parameter's name, as the module declared it.
    fn name(&self) -> &str;
}

/// A secret parameter.
pub trait Secret {
    /// The parameter's name, as the module declared it.
    fn name(&self) -> &str;
}

impl Variable for Named<'_> {
    fn name(&self) -> &str {
        self.0
    }
}

impl Secret for Named<'_> {
    fn name(&self) -> &str {
        self.0
    }
}

/// The variable's value; `unresolved_variable` when it has none.
pub fn var(variable: impl Variable) -> Result<Value, HostError> {
    Ok(first(host_call("tenant.var", &json!([variable.name()]))?))
}

/// The secret's reference, `{{secret.NAME}}` of the secret the step binds
/// the parameter to, never its value. `unresolved_variable` when the
/// secret does not resolve.
pub fn secret(secret: impl Secret) -> Result<String, HostError> {
    match first(host_call("tenant.secret", &json!([secret.name()]))?) {
        Value::String(reference) => Ok(reference),
        other => Ok(other.to_string()),
    }
}
