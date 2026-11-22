//! An example module: transforms every JSON record of the body as it
//! reads it, without building the body as a tree, so a body of many
//! megabytes costs about twice its size in memory.
//!
//! The configuration is a JSON object; every key is optional:
//!
//! ```json
//! {
//!   "records": "data.items",
//!   "where": [{"field": "status", "op": "eq", "value": "active"},
//!             {"field": "price", "op": "gte", "value": 10}],
//!   "keep": ["id", "name", "price", "status"],
//!   "drop": ["internal"],
//!   "rename": {"name": "title"},
//!   "set": {"source": "proxy", "lt": "req"},
//!   "limit": 1000
//! }
//! ```
//!
//!   * `records`: where the records are, a dotted path of object fields
//!     to a JSON array (`"data.items"`); without it the body itself is the
//!     array, or one object. Everything around the array is copied as it
//!     stands.
//!   * `where`: conditions a record must all meet to stay: `eq`, `ne`,
//!     `gt`, `gte`, `lt`, `lte` (numbers with numbers, strings with
//!     strings), `contains` (a substring of a string, an element of an
//!     array), `exists` and `missing` (no `value`).
//!   * `keep`: the only fields a record keeps; `drop`: fields it loses.
//!   * `rename`: a field's new name, in its place.
//!   * `set`: fields given a value, in place when the record has them,
//!     else after its last field.
//!   * `limit`: the most records the result holds, after `where`.
//!
//! A record's fields keep their order and their exact text. The module
//! makes no host calls and declares no parameters.

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::fmt;

use alternera_guest::{Env, Failure, Problem, Reply, Side, fail};
use serde::Deserialize;
use serde::de::{self, DeserializeSeed, Deserializer, MapAccess, SeqAccess, Visitor};
use serde_json::Value;
use serde_json::value::RawValue;

const SHAPE: &str = "the configuration is an object of records, where, keep, drop, rename, set and limit, each optional";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Config {
    #[serde(default)]
    records: Option<String>,
    #[serde(default, rename = "where")]
    conditions: Vec<Condition>,
    #[serde(default)]
    keep: Option<Vec<String>>,
    #[serde(default)]
    drop: Vec<String>,
    #[serde(default)]
    rename: BTreeMap<String, String>,
    #[serde(default)]
    set: serde_json::Map<String, Value>,
    #[serde(default)]
    limit: Option<u64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Condition {
    field: String,
    op: Op,
    #[serde(default)]
    value: Option<Value>,
}

#[derive(Deserialize, Clone, Copy, PartialEq, Debug)]
#[serde(rename_all = "lowercase")]
enum Op {
    Eq,
    Ne,
    Gt,
    Gte,
    Lt,
    Lte,
    Contains,
    Exists,
    Missing,
}

/// The configuration ready for the body: names already written as JSON.
struct Plan {
    path: Vec<String>,
    conditions: Vec<Condition>,
    keep: Option<Vec<String>>,
    drop: Vec<String>,
    rename: Vec<(String, Vec<u8>)>,
    set: Vec<(String, Vec<u8>)>,
    limit: Option<u64>,
}

fn run(config: &str, env: &Env) -> Result<Reply, Failure> {
    let plan = parse(config).map_err(|p| Failure::script_error(p.message, p.line))?;
    let body = match env.body() {
        Some(body) if !body.iter().all(u8::is_ascii_whitespace) => body,
        // Nothing to transform: the step leaves the body as it is.
        _ => return Ok(Reply::nothing()),
    };
    let status = match env.own() {
        Side::Request => 400,
        Side::Response => 502,
    };
    match transform(&plan, &body) {
        Ok(out) => Ok(Reply::bytes(out).content_type("application/json")),
        Err(error) => Err(fail(
            "invalid_body",
            if error.is_data() {
                format!("the body is not JSON records: {error}")
            } else {
                format!("the body is not JSON: {error}")
            },
            Some(status),
        )),
    }
}

fn check(config: &str) -> Vec<Problem> {
    match parse(config) {
        Ok(_) => Vec::new(),
        Err(problem) => vec![problem],
    }
}

alternera_guest::export!(run, check);

fn parse(config: &str) -> Result<Plan, Problem> {
    let config: Config = if config.trim().is_empty() {
        return Err(Problem::new(capitalised(SHAPE)));
    } else {
        serde_json::from_str(config).map_err(|error| {
            let line = u32::try_from(error.line()).ok().filter(|&line| line > 0);
            let message = without_position(&error.to_string());
            Problem {
                line,
                message: capitalised(&format!("{message}; {SHAPE}")),
            }
        })?
    };

    for condition in &config.conditions {
        let wants_value = !matches!(condition.op, Op::Exists | Op::Missing);
        match (&condition.value, wants_value) {
            (None, true) => {
                return Err(Problem::new(format!(
                    "The condition on \"{}\" needs a value to compare with",
                    condition.field
                )));
            }
            (Some(_), false) => {
                return Err(Problem::new(format!(
                    "The condition on \"{}\" takes no value: it only asks whether the field is there",
                    condition.field
                )));
            }
            _ => {}
        }
    }

    let path = match config.records.as_deref() {
        None | Some("") => Vec::new(),
        Some(path) => {
            let parts: Vec<String> = path.split('.').map(str::to_owned).collect();
            if parts.iter().any(String::is_empty) {
                return Err(Problem::new(format!(
                    "records is a dotted path of field names, like \"data.items\", got \"{path}\""
                )));
            }
            parts
        }
    };

    let written = |name: &str| {
        let mut out = serde_json::to_vec(name).expect("a string is JSON");
        out.push(b':');
        out
    };

    Ok(Plan {
        path,
        conditions: config.conditions,
        keep: config.keep,
        drop: config.drop,
        rename: config
            .rename
            .iter()
            .map(|(from, to)| (from.clone(), written(to)))
            .collect(),
        set: config
            .set
            .iter()
            .map(|(name, value)| {
                let mut out = written(name);
                out.extend(serde_json::to_vec(value).expect("a value is JSON"));
                (name.clone(), out)
            })
            .collect(),
        limit: config.limit,
    })
}

/// The body transformed, in the same shape.
fn transform(plan: &Plan, body: &[u8]) -> Result<Vec<u8>, serde_json::Error> {
    let mut out = Vec::with_capacity(body.len() + body.len() / 8);
    let mut emitted = 0;
    let mut de = serde_json::Deserializer::from_slice(body);
    At {
        plan,
        path: &plan.path,
        out: &mut out,
        emitted: &mut emitted,
    }
    .deserialize(&mut de)?;
    de.end()?;
    Ok(out)
}

/// The value at `path` below this one: the records when the path is used
/// up, else an object whose field on the path is followed and whose other
/// fields are copied.
struct At<'a> {
    plan: &'a Plan,
    path: &'a [String],
    out: &'a mut Vec<u8>,
    emitted: &'a mut u64,
}

impl<'de> DeserializeSeed<'de> for At<'_> {
    type Value = ();

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<(), D::Error> {
        if self.path.is_empty() {
            deserializer.deserialize_any(Records {
                plan: self.plan,
                out: self.out,
                emitted: self.emitted,
            })
        } else {
            deserializer.deserialize_map(self)
        }
    }
}

impl<'de> Visitor<'de> for At<'_> {
    type Value = ();

    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        write!(f, "an object with the field \"{}\"", self.path[0])
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<(), A::Error> {
        self.out.push(b'{');
        let mut first = true;
        while let Some(key) = map.next_key::<Key<'de>>()? {
            if !first {
                self.out.push(b',');
            }
            first = false;
            self.out
                .extend(serde_json::to_vec(key.0.as_ref()).map_err(de::Error::custom)?);
            self.out.push(b':');
            if key.0 == self.path[0].as_str() {
                map.next_value_seed(At {
                    plan: self.plan,
                    path: &self.path[1..],
                    out: &mut *self.out,
                    emitted: &mut *self.emitted,
                })?;
            } else {
                let value: &'de RawValue = map.next_value()?;
                self.out.extend_from_slice(value.get().as_bytes());
            }
        }
        self.out.push(b'}');
        Ok(())
    }
}

/// An array of records, or one record.
struct Records<'a> {
    plan: &'a Plan,
    out: &'a mut Vec<u8>,
    emitted: &'a mut u64,
}

impl<'de> Visitor<'de> for Records<'_> {
    type Value = ();

    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("a JSON array of objects, or an object")
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<(), A::Error> {
        self.out.push(b'[');
        let mut first = true;
        while let Some(record) = seq.next_element::<Record<'de>>()? {
            if self.plan.limit.is_some_and(|limit| *self.emitted >= limit)
                || !record.matches(&self.plan.conditions)
            {
                continue;
            }
            if !first {
                self.out.push(b',');
            }
            first = false;
            record.write(self.plan, self.out);
            *self.emitted += 1;
        }
        self.out.push(b']');
        Ok(())
    }

    fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<(), A::Error> {
        let record = Record::read(map)?;
        // One record: the result is the record, or `null` when it does not
        // meet the conditions.
        if record.matches(&self.plan.conditions) {
            record.write(self.plan, self.out);
        } else {
            self.out.extend_from_slice(b"null");
        }
        Ok(())
    }
}

/// A record's fields, borrowed from the body.
struct Record<'de>(Vec<(Key<'de>, &'de RawValue)>);

impl<'de> de::Deserialize<'de> for Record<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct RecordVisitor;

        impl<'de> Visitor<'de> for RecordVisitor {
            type Value = Record<'de>;

            fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
                f.write_str("a JSON object")
            }

            fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Record<'de>, A::Error> {
                Record::read(map)
            }
        }

        deserializer.deserialize_map(RecordVisitor)
    }
}

impl<'de> Record<'de> {
    fn read<A: MapAccess<'de>>(mut map: A) -> Result<Self, A::Error> {
        let mut fields = Vec::new();
        while let Some(key) = map.next_key::<Key<'de>>()? {
            let value: &'de RawValue = map.next_value()?;
            fields.push((key, value));
        }
        Ok(Record(fields))
    }

    /// The field's value; a field named twice takes its last value, as a
    /// JSON parser commonly does.
    fn get(&self, name: &str) -> Option<&'de RawValue> {
        self.0
            .iter()
            .rev()
            .find(|(key, _)| key.0 == name)
            .map(|(_, value)| *value)
    }

    fn matches(&self, conditions: &[Condition]) -> bool {
        conditions.iter().all(|condition| {
            let found = self.get(&condition.field);
            match condition.op {
                Op::Exists => found.is_some(),
                Op::Missing => found.is_none(),
                op => {
                    let Some(raw) = found else { return false };
                    let Ok(value) = serde_json::from_str::<Value>(raw.get()) else {
                        return false;
                    };
                    compare(op, &value, condition.value.as_ref().expect("checked"))
                }
            }
        })
    }

    fn write(&self, plan: &Plan, out: &mut Vec<u8>) {
        out.push(b'{');
        let mut first = true;
        let mut put = |out: &mut Vec<u8>, bytes: &[&[u8]]| {
            if !first {
                out.push(b',');
            }
            first = false;
            for part in bytes {
                out.extend_from_slice(part);
            }
        };
        let mut set_done = vec![false; plan.set.len()];
        let mut written: Vec<&str> = Vec::new();
        for (key, value) in &self.0 {
            let name = key.0.as_ref();
            // A field named twice is written once, with its last value.
            if written.contains(&name) {
                continue;
            }
            written.push(name);
            if let Some(at) = plan.set.iter().position(|(set, _)| set == name) {
                set_done[at] = true;
                put(out, &[&plan.set[at].1]);
                continue;
            }
            if plan.drop.iter().any(|drop| drop == name)
                || plan
                    .keep
                    .as_ref()
                    .is_some_and(|keep| !keep.iter().any(|kept| kept == name))
            {
                continue;
            }
            let value = self.get(name).unwrap_or(value).get().as_bytes();
            match plan.rename.iter().find(|(from, _)| from == name) {
                Some((_, to)) => put(out, &[to, value]),
                None => {
                    let key = serde_json::to_vec(name).expect("a string is JSON");
                    put(out, &[&key, b":", value]);
                }
            }
        }
        for (at, (_, field)) in plan.set.iter().enumerate() {
            if !set_done[at] {
                put(out, &[field]);
            }
        }
        out.push(b'}');
    }
}

fn compare(op: Op, value: &Value, with: &Value) -> bool {
    match op {
        Op::Eq => same(value, with),
        Op::Ne => !same(value, with),
        Op::Gt | Op::Gte | Op::Lt | Op::Lte => {
            let order = match (value, with) {
                (Value::Number(a), Value::Number(b)) => a
                    .as_f64()
                    .zip(b.as_f64())
                    .and_then(|(a, b)| a.partial_cmp(&b)),
                (Value::String(a), Value::String(b)) => Some(a.cmp(b)),
                _ => None,
            };
            match order {
                Some(order) => match op {
                    Op::Gt => order.is_gt(),
                    Op::Gte => order.is_ge(),
                    Op::Lt => order.is_lt(),
                    _ => order.is_le(),
                },
                None => false,
            }
        }
        Op::Contains => match (value, with) {
            (Value::String(text), Value::String(part)) => text.contains(part.as_str()),
            (Value::Array(items), with) => items.iter().any(|item| same(item, with)),
            _ => false,
        },
        Op::Exists | Op::Missing => unreachable!("answered without the value"),
    }
}

/// Equal values; numbers by value, so `10` equals `10.0`.
fn same(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Number(a), Value::Number(b)) => a.as_f64() == b.as_f64(),
        _ => a == b,
    }
}

/// A field name, borrowed from the body unless it holds an escape.
struct Key<'de>(Cow<'de, str>);

impl<'de> de::Deserialize<'de> for Key<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct KeyVisitor;

        impl<'de> Visitor<'de> for KeyVisitor {
            type Value = Key<'de>;

            fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
                f.write_str("a field name")
            }

            fn visit_borrowed_str<E: de::Error>(self, v: &'de str) -> Result<Key<'de>, E> {
                Ok(Key(Cow::Borrowed(v)))
            }

            fn visit_str<E: de::Error>(self, v: &str) -> Result<Key<'de>, E> {
                Ok(Key(Cow::Owned(v.to_owned())))
            }

            fn visit_string<E: de::Error>(self, v: String) -> Result<Key<'de>, E> {
                Ok(Key(Cow::Owned(v)))
            }
        }

        deserializer.deserialize_str(KeyVisitor)
    }
}

/// A parser's message without its " at line N column M", which the
/// problem carries as its line.
fn without_position(message: &str) -> String {
    match message.rfind(" at line ") {
        Some(at) => message[..at].to_string(),
        None => message.to_string(),
    }
}

fn capitalised(message: &str) -> String {
    let mut chars = message.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().chain(chars).collect(),
        None => String::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn plan(config: &str) -> Plan {
        parse(config).unwrap_or_else(|p| panic!("{p:?}"))
    }

    fn transformed(config: &str, body: &str) -> String {
        String::from_utf8(transform(&plan(config), body.as_bytes()).unwrap()).unwrap()
    }

    #[test]
    fn sets_a_field_on_every_record_compactly() {
        assert_eq!(
            transformed(r#"{"set": {"lt": "req"}}"#, r#"[{"id": 1}, {"id": 2, "lt": "x"}]"#),
            r#"[{"id":1,"lt":"req"},{"id":2,"lt":"req"}]"#
        );
    }

    #[test]
    fn filters_keeps_renames_and_limits() {
        let config = r#"{
          "where": [{"field": "price", "op": "gte", "value": 10},
                    {"field": "tags", "op": "contains", "value": "new"}],
          "keep": ["id", "name", "price"],
          "rename": {"name": "title"},
          "limit": 2
        }"#;
        let body = r#"[
          {"id": 1, "name": "a", "price": 5, "tags": ["new"]},
          {"id": 2, "name": "b", "price": 10.0, "tags": ["new"], "x": 1},
          {"id": 3, "name": "c", "price": 99, "tags": []},
          {"id": 4, "name": "d", "price": 12.50, "tags": ["new", "sale"]},
          {"id": 5, "name": "e", "price": 50, "tags": ["new"]}
        ]"#;
        assert_eq!(
            transformed(config, body),
            r#"[{"id":2,"title":"b","price":10.0},{"id":4,"title":"d","price":12.50}]"#
        );
    }

    #[test]
    fn follows_a_path_and_copies_what_is_around_it() {
        let config = r#"{"records": "data.items", "drop": ["secret"], "where": [{"field": "ok", "op": "exists"}]}"#;
        let body = r#"{"meta": {"n": 2}, "data": {"items": [{"id": 1, "ok": true, "secret": "s"}, {"id": 2}], "page": 1}}"#;
        assert_eq!(
            transformed(config, body),
            r#"{"meta":{"n": 2},"data":{"items":[{"id":1,"ok":true}],"page":1}}"#
        );
    }

    #[test]
    fn one_object_is_one_record() {
        assert_eq!(
            transformed(r#"{"set": {"a": [1]}}"#, r#"{"b": "x"}"#),
            r#"{"b":"x","a":[1]}"#
        );
        assert_eq!(
            transformed(r#"{"where": [{"field": "b", "op": "missing"}]}"#, r#"{"b": 1}"#),
            "null"
        );
    }

    #[test]
    fn refuses_bodies_that_are_not_records() {
        let p = plan("{}");
        assert!(transform(&p, b"[1]").is_err());
        assert!(transform(&p, b"42").is_err());
        assert!(transform(&p, b"{\"a\": 1} x").is_err());
        assert!(transform(&p, b"not json").is_err());
    }

    #[test]
    fn checks_the_configuration() {
        assert!(check("{}").is_empty());
        assert!(check(r#"{"set": {"lt": "req"}}"#).is_empty());
        assert!(check("  ")[0].message.starts_with("The configuration is"));
        let problem = &check("{\n  \"limt\": 1\n}")[0];
        assert_eq!(problem.line, Some(2));
        assert!(problem.message.contains("nknown field"), "{problem:?}");
        let problem = &check(r#"{"where": [{"field": "a", "op": "eq"}]}"#)[0];
        assert!(problem.message.contains("needs a value"), "{problem:?}");
        let problem = &check(r#"{"where": [{"field": "a", "op": "exists", "value": 1}]}"#)[0];
        assert!(problem.message.contains("takes no value"), "{problem:?}");
        let problem = &check(r#"{"where": [{"field": "a", "op": "like", "value": 1}]}"#)[0];
        assert!(problem.message.contains("nknown variant"), "{problem:?}");
        let problem = &check(r#"{"records": "a..b"}"#)[0];
        assert!(problem.message.contains("dotted path"), "{problem:?}");
    }
}
