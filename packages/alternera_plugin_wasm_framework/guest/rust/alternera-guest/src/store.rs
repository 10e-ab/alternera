//! The tenant's key/value stores, through the store parameters a module
//! declares with [`uses!`](crate::uses!).
//!
//! Each helper takes a parameter that may do its operation: a handle from
//! `params::stores`, whose operations are checked when the module builds,
//! or a [`Named`](crate::Named), which the host checks when it runs. The
//! options and error types are the Script step's.

use serde_json::{Map, Value, json};

use crate::HostError;
use crate::host::{Named, first, host_call};

/// A store parameter.
pub trait Store {
    /// The parameter's name, as the module declared it.
    fn name(&self) -> &str;
}

/// A store parameter declared with `get`.
pub trait Get: Store {}
/// A store parameter declared with `put`.
pub trait Put: Store {}
/// A store parameter declared with `update`.
pub trait Update: Store {}
/// A store parameter declared with `delete`.
pub trait Delete: Store {}
/// A store parameter declared with `list`.
pub trait List: Store {}

impl Store for Named<'_> {
    fn name(&self) -> &str {
        self.0
    }
}
impl Get for Named<'_> {}
impl Put for Named<'_> {}
impl Update for Named<'_> {}
impl Delete for Named<'_> {}
impl List for Named<'_> {}

/// The value under `key`, None when there is none.
pub fn get(store: impl Get, key: &str) -> Result<Option<Value>, HostError> {
    let value = first(host_call("store.get", &json!([store.name(), key]))?);
    Ok(if value.is_null() { None } else { Some(value) })
}

/// The value under `key`, or `default` when there is none.
pub fn get_or(store: impl Get, key: &str, default: Value) -> Result<Value, HostError> {
    Ok(first(host_call(
        "store.get",
        &json!([store.name(), key, default]),
    )?))
}

/// How [`put`] writes.
#[derive(Clone, Copy, Debug, Default)]
pub struct PutOptions {
    /// Seconds the entry lives, 0 for ever; None for the store's default.
    pub ttl: Option<u64>,
    /// Writes only when the key holds nothing.
    pub if_absent: bool,
}

/// Writes `value` under `key`: true when written, false when `if_absent`
/// found the key taken.
pub fn put(store: impl Put, key: &str, value: &Value, opts: PutOptions) -> Result<bool, HostError> {
    let mut options = Map::new();
    if let Some(ttl) = opts.ttl {
        options.insert("ttl".into(), ttl.into());
    }
    if opts.if_absent {
        options.insert("if_absent".into(), true.into());
    }
    let answer = host_call("store.put", &json!([store.name(), key, value, options]))?;
    Ok(answer.first() == Some(&Value::Bool(true)))
}

/// Updates the value under `key` in place, with the Script step's options
/// (`mode` replace, increment, append...; `value`, `by`,
/// `create_if_missing`, `initial`, `ttl`): the new value, or None when
/// the key holds nothing and `create_if_missing` is off.
pub fn update(store: impl Update, key: &str, opts: &Value) -> Result<Option<Value>, HostError> {
    let answer = host_call("store.update", &json!([store.name(), key, opts]))?;
    match answer.as_slice() {
        [Value::Bool(false), Value::String(why)] if why == "store_key_not_found" => Ok(None),
        _ => Ok(Some(first(answer))),
    }
}

/// Deletes `key`: whether there was something to delete.
pub fn delete(store: impl Delete, key: &str) -> Result<bool, HostError> {
    let answer = host_call("store.delete", &json!([store.name(), key]))?;
    Ok(answer.first() == Some(&Value::Bool(true)))
}

/// An entry [`list`] answers.
#[derive(Clone, Debug)]
pub struct Entry {
    /// The key.
    pub key: String,
    /// The value.
    pub value: Value,
    /// Seconds since it was written.
    pub age: f64,
}

/// What [`list`] answers: the entries, and whether there were more.
#[derive(Clone, Debug)]
pub struct Listed {
    /// The entries, at most `limit` (100 by default, 1,000 at most).
    pub entries: Vec<Entry>,
    /// Whether the store held more than were listed.
    pub truncated: bool,
}

/// Lists entries, with the options `prefix` and `limit` (`json!({})` for
/// none).
pub fn list(store: impl List, opts: &Value) -> Result<Listed, HostError> {
    let mut answer = host_call("store.list", &json!([store.name(), opts]))?.into_iter();
    let entries = match answer.next() {
        Some(Value::Array(entries)) => entries
            .into_iter()
            .map(|mut entry| Entry {
                key: entry["key"].as_str().unwrap_or_default().to_string(),
                value: entry["value"].take(),
                age: entry["age"].as_f64().unwrap_or_default(),
            })
            .collect(),
        _ => Vec::new(),
    };
    let truncated = answer.next() == Some(Value::Bool(true));
    Ok(Listed { entries, truncated })
}
