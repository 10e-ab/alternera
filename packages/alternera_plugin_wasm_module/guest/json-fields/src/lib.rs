//! An example module: rebuilds each JSON record of the body with the
//! fields its configuration maps.
//!
//! The configuration is a JSON object mapping each output field to the
//! input field it takes its value from:
//!
//! ```json
//! {"customerId": "id", "customerName": "name", "unitPrice": "price"}
//! ```
//!
//! The body is a JSON array of objects, or one object. The result has the
//! same shape, each record rebuilt field for field in the configuration's
//! order; an input field a record lacks is left out of it. The values are
//! copied as they stand, so a number or a nested object keeps its exact
//! text. The module makes no host calls and declares no parameters.

use std::borrow::Cow;
use std::fmt;

use alternera_guest::{Env, Failure, Problem, Reply, Side, fail};
use serde::de::{self, DeserializeSeed, Deserializer, MapAccess, SeqAccess, Visitor};
use serde_json::value::RawValue;

const SHAPE: &str = "the configuration maps output fields to input fields: {\"out\": \"in\"}";

/// The configuration, in its order: each output field, already written as
/// a JSON string, and the input field it takes.
struct Fields(Vec<(Vec<u8>, String)>);

fn run(config: &str, env: &Env) -> Result<Reply, Failure> {
    let fields = parse(config).map_err(|p| Failure::script_error(p.message, p.line))?;
    let body = match env.body() {
        Some(body) if !body.iter().all(u8::is_ascii_whitespace) => body,
        // Nothing to rebuild: the step leaves the body as it is.
        _ => return Ok(Reply::nothing()),
    };
    let status = match env.own() {
        Side::Request => 400,
        Side::Response => 502,
    };
    match rebuild(&fields, &body) {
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

fn parse(config: &str) -> Result<Fields, Problem> {
    if config.trim().is_empty() {
        return Err(Problem::new(SHAPE));
    }
    let mut de = serde_json::Deserializer::from_str(config);
    let fields = de
        .deserialize_map(ConfigVisitor)
        .and_then(|fields| de.end().map(|()| fields))
        .map_err(|error| {
            let line = u32::try_from(error.line()).ok().filter(|&line| line > 0);
            let message = without_position(&error.to_string());
            let message = if error.is_data() || error.is_syntax() {
                format!("{message}; {SHAPE}")
            } else {
                message
            };
            Problem {
                line,
                message: capitalised(&message),
            }
        })?;
    if fields.0.is_empty() {
        return Err(Problem::new(format!("No field is mapped; {SHAPE}")));
    }
    Ok(fields)
}

struct ConfigVisitor;

impl<'de> Visitor<'de> for ConfigVisitor {
    type Value = Fields;

    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("a JSON object of output field names to input field names")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Fields, A::Error> {
        let mut fields: Vec<(Vec<u8>, String)> = Vec::new();
        let mut names: Vec<String> = Vec::new();
        while let Some(out) = map.next_key::<String>()? {
            let input = map.next_value_seed(InputName(&out))?;
            if names.contains(&out) {
                return Err(de::Error::custom(format!(
                    "the output field \"{out}\" is mapped twice"
                )));
            }
            let mut written = serde_json::to_vec(&out).map_err(de::Error::custom)?;
            written.push(b':');
            names.push(out);
            fields.push((written, input));
        }
        Ok(Fields(fields))
    }
}

/// An input field name, for the output field it is mapped to: the parser
/// names that field when the value is not a string, at its line.
struct InputName<'a>(&'a str);

impl<'de> DeserializeSeed<'de> for InputName<'_> {
    type Value = String;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<String, D::Error> {
        deserializer.deserialize_string(self)
    }
}

impl<'de> Visitor<'de> for InputName<'_> {
    type Value = String;

    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        write!(
            f,
            "the name of the input field \"{}\" takes, a string",
            self.0
        )
    }

    fn visit_str<E: de::Error>(self, v: &str) -> Result<String, E> {
        Ok(v.to_owned())
    }

    fn visit_string<E: de::Error>(self, v: String) -> Result<String, E> {
        Ok(v)
    }
}

/// The body rebuilt, in the same shape.
fn rebuild(fields: &Fields, body: &[u8]) -> Result<Vec<u8>, serde_json::Error> {
    let mut out = Vec::with_capacity(body.len());
    let mut de = serde_json::Deserializer::from_slice(body);
    de.deserialize_any(Top {
        fields,
        out: &mut out,
    })?;
    de.end()?;
    Ok(out)
}

struct Top<'a> {
    fields: &'a Fields,
    out: &'a mut Vec<u8>,
}

impl<'de> Visitor<'de> for Top<'_> {
    type Value = ();

    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("a JSON array of objects, or an object")
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<(), A::Error> {
        self.out.push(b'[');
        let mut first = true;
        loop {
            let seed = RecordSeed {
                fields: self.fields,
                out: &mut *self.out,
                comma: !first,
            };
            if seq.next_element_seed(seed)?.is_none() {
                break;
            }
            first = false;
        }
        self.out.push(b']');
        Ok(())
    }

    fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<(), A::Error> {
        RecordVisitor {
            fields: self.fields,
            out: self.out,
        }
        .visit_map(map)
    }
}

struct RecordSeed<'a> {
    fields: &'a Fields,
    out: &'a mut Vec<u8>,
    comma: bool,
}

impl<'de> DeserializeSeed<'de> for RecordSeed<'_> {
    type Value = ();

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<(), D::Error> {
        if self.comma {
            self.out.push(b',');
        }
        deserializer.deserialize_map(RecordVisitor {
            fields: self.fields,
            out: self.out,
        })
    }
}

struct RecordVisitor<'a> {
    fields: &'a Fields,
    out: &'a mut Vec<u8>,
}

impl<'de> Visitor<'de> for RecordVisitor<'_> {
    type Value = ();

    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("a JSON object")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<(), A::Error> {
        // The record's fields, borrowed from the body; a field named twice
        // takes its last value, as a JSON parser commonly does.
        let mut record: Vec<(Key<'de>, &'de RawValue)> = Vec::new();
        while let Some(key) = map.next_key::<Key<'de>>()? {
            let value: &'de RawValue = map.next_value()?;
            record.push((key, value));
        }
        self.out.push(b'{');
        let mut first = true;
        for (out_name, input) in &self.fields.0 {
            let found = record.iter().rev().find(|(key, _)| key.0 == input.as_str());
            if let Some((_, value)) = found {
                if !first {
                    self.out.push(b',');
                }
                first = false;
                self.out.extend_from_slice(out_name);
                self.out.extend_from_slice(value.get().as_bytes());
            }
        }
        self.out.push(b'}');
        Ok(())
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

    fn fields(config: &str) -> Fields {
        parse(config).unwrap_or_else(|p| panic!("{p:?}"))
    }

    fn rebuilt(config: &str, body: &str) -> String {
        String::from_utf8(rebuild(&fields(config), body.as_bytes()).unwrap()).unwrap()
    }

    #[test]
    fn rebuilds_an_array_in_the_configuration_order() {
        let config = r#"{"customerId": "id", "customerName": "name", "unitPrice": "price"}"#;
        let body = r#"[{"price": 1.50, "name": "A\"b", "id": 7, "x": [1]}, {"id": 8}]"#;
        assert_eq!(
            rebuilt(config, body),
            r#"[{"customerId":7,"customerName":"A\"b","unitPrice":1.50},{"customerId":8}]"#
        );
    }

    #[test]
    fn rebuilds_one_object() {
        assert_eq!(
            rebuilt(r#"{"b": "a", "a": "b"}"#, r#"{"a": {"n": 1}, "b": null}"#),
            r#"{"b":{"n": 1},"a":null}"#
        );
    }

    #[test]
    fn refuses_bodies_that_are_not_records() {
        let f = fields(r#"{"a": "a"}"#);
        assert!(rebuild(&f, b"[1]").is_err());
        assert!(rebuild(&f, b"42").is_err());
        assert!(rebuild(&f, b"{\"a\": 1} x").is_err());
        assert!(rebuild(&f, b"not json").is_err());
    }

    #[test]
    fn checks_the_configuration() {
        assert_eq!(check(r#"{"a": "b"}"#), vec![]);
        assert_eq!(check("  ")[0].message, SHAPE);
        assert_eq!(check("{}")[0].line, None);
        let problem = &check("{\n  \"a\": 1\n}")[0];
        assert_eq!(problem.line, Some(2));
        assert!(
            problem
                .message
                .starts_with("Invalid type: integer `1`, expected the name of"),
            "{problem:?}"
        );
        let problem = &check("{\n\"a\": \"b\",\n\"a\": \"c\"}")[0];
        assert_eq!(problem.line, Some(3));
        assert!(problem.message.contains("mapped twice"), "{problem:?}");
        let problem = &check("[\"a\"]")[0];
        assert_eq!(problem.line, Some(1));
        assert!(problem.message.starts_with("Invalid type"), "{problem:?}");
        let problem = &check("{\"a\": \"b\"\n,}")[0];
        assert_eq!(problem.line, Some(2));
    }
}
