//! The module plugin's test module: one named parameter of each kind, and
//! a host call through each, so the tests can check how the step binds
//! parameters and refuses what a module did not declare.
//!
//! The configuration is `{"do": WHAT}`; `run` does it and returns what
//! came of it, `{"ok": true, "value": ...}` or, for a host call the host
//! refused, `{"error": {"type": ..., "message": ...}}`. The value goes
//! out as JSON when the step's target takes a value, else as JSON text
//! with the content type `application/json`.
//!
//! | WHAT | does |
//! |---|---|
//! | `store` | puts `{"n": 1}` under `"k"` in `sessions`, then gets it |
//! | `pipeline` | calls `enrich` with `{"x": 1}` |
//! | `var` | reads the variable `region` |
//! | `secret` | reads the secret `api_key` |
//! | `log` | logs "hello" |
//! | `undeclared_name` | `store.get` on `other`, which it does not declare |
//! | `undeclared_op` | `store.delete` on `sessions`, declared without delete |
//! | `alloc` | allocates 1 MiB at a time until refused: `memory_limit` |
//! | `body` | returns its own body unchanged |

use alternera_guest::store::{self, PutOptions};
use alternera_guest::{
    Env, Failure, HostError, Mode, Named, Problem, Reply, Value, fail, json, log, pipeline, tenant,
};

alternera_guest::uses! {
    stores: { sessions: [get, put] },
    pipelines: [enrich],
    variables: [region],
    secrets: [api_key],
}

const WHATS: [&str; 9] = [
    "store",
    "pipeline",
    "var",
    "secret",
    "log",
    "undeclared_name",
    "undeclared_op",
    "alloc",
    "body",
];

fn run(config: &str, env: &Env) -> Result<Reply, Failure> {
    let what = what(config).map_err(|p| Failure::script_error(p.message, p.line))?;
    let outcome = match what.as_str() {
        "store" => store::put(
            params::stores::sessions,
            "k",
            &json!({"n": 1}),
            PutOptions::default(),
        )
        .and_then(|_| store::get(params::stores::sessions, "k"))
        .map(|value| value.unwrap_or(Value::Null)),
        "pipeline" => pipeline::call(params::pipelines::enrich, &json!({"x": 1})),
        "var" => tenant::var(params::variables::region),
        "secret" => tenant::secret(params::secrets::api_key).map(Value::String),
        "log" => {
            log("hello");
            Ok(Value::Bool(true))
        }
        // The typed handles would not compile these two: the host must
        // refuse them.
        "undeclared_name" => store::get(Named("other"), "k").map(|v| v.unwrap_or(Value::Null)),
        "undeclared_op" => store::delete(Named("sessions"), "k").map(Value::Bool),
        "alloc" => {
            let mut held: Vec<Vec<u8>> = Vec::new();
            loop {
                held.push(std::hint::black_box(vec![1u8; 1 << 20]));
            }
        }
        "body" => {
            return Ok(match env.body() {
                Some(body) => Reply::bytes(body),
                None => Reply::nothing(),
            });
        }
        other => return Err(fail("bad_config", format!("unknown do: {other}"), None)),
    };
    Ok(answer(env, described(outcome)))
}

fn check(config: &str) -> Vec<Problem> {
    match what(config) {
        Ok(_) => Vec::new(),
        Err(problem) => vec![problem],
    }
}

alternera_guest::export!(run, check);

fn what(config: &str) -> Result<String, Problem> {
    let parsed: Value = alternera_guest::serde_json::from_str(config).map_err(|error| Problem {
        line: u32::try_from(error.line()).ok().filter(|&l| l > 0),
        message: error.to_string(),
    })?;
    match parsed.get("do").and_then(Value::as_str) {
        Some(what) if WHATS.contains(&what) => Ok(what.to_string()),
        _ => Err(Problem::new(format!(
            "the configuration is {{\"do\": WHAT}}, WHAT one of {}",
            WHATS.join(", ")
        ))),
    }
}

fn described(outcome: Result<Value, HostError>) -> Value {
    match outcome {
        Ok(value) => json!({"ok": true, "value": value}),
        Err(error) => json!({"error": {"type": error.kind, "message": error.message}}),
    }
}

fn answer(env: &Env, value: Value) -> Reply {
    match env.mode() {
        Mode::Value => Reply::json(value),
        Mode::String => Reply::text(value.to_string()).content_type("application/json"),
    }
}
