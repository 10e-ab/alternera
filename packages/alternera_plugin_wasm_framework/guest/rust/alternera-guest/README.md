# alternera-guest

The guest side of the Alternera WebAssembly module interface, version 0,
in Rust: the same contract as `c_src/alternera_guest.h`, for a module a
user uploads into a pipeline step. Not published; depend on it by path.

```toml
[lib]
crate-type = ["cdylib"]

[dependencies]
alternera-guest = { path = ".../alternera_plugin_wasm_framework/guest/rust/alternera-guest" }

[profile.release]
opt-level = "s"
lto = true
panic = "abort"
codegen-units = 1
strip = "debuginfo"
```

```rust
use alternera_guest::{Env, Failure, Problem, Reply, json, store};

alternera_guest::uses! {
    stores: { sessions: [get, put] },
}

fn run(config: &str, env: &Env) -> Result<Reply, Failure> {
    let seen = store::get(params::stores::sessions, "seen")?;
    Ok(Reply::json(json!({"config": config, "seen": seen, "own": env.req()["path"]})))
}

fn check(config: &str) -> Vec<Problem> {
    if config.is_empty() { vec![Problem::new("say something")] } else { vec![] }
}

alternera_guest::export!(run, check);
```

Build with `cargo build --release --target wasm32-wasip1`; the module is
`target/wasm32-wasip1/release/<crate>.wasm`.

- `export!(run)` / `export!(run, check)` defines the exports
  (`alternera_abi`, `alternera_alloc`, `alternera_run`, `alternera_check`,
  `alternera_allocation_refused`) and the global allocator, which notes a
  refused allocation so the step fails with `memory_limit`.
- `Env` reads the env JSON (`req()`, `res()`, `vars()`, `steps()`,
  `input()`, `own()`, `mode()`...) and the bodies, which are copied in only
  when `body()`, `request_body()`, `response_body()` or `read_body()` asks.
- `Reply` returns bytes, text or a JSON value with an optional content
  type, or nothing, plus named outputs; `Failure` is `fail(type, message,
  status)`, a script error with an optional line, an invalid result, or a
  `HostError` passed up with `?`.
- `uses!` declares the named parameters and writes the `alternera.uses`
  custom section; `params::…` handles go to `store`, `pipeline` and
  `tenant`, and a store operation not declared does not compile.
  `uses_json!` writes the section from a JSON text instead, and `Named`
  reaches a parameter by name. `log` and `host_call` are always there.

`packages/alternera_plugin_wasm_module/guest/json-fields` is an example
module, with a build script that pins the toolchain and gives
byte-identical builds.
