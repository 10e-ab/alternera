# alternera_plugin_wasm_module

The WebAssembly module step: runs a compiled module the user uploads into
the step itself, on the request or the response, in a fresh WebAssembly
instance per call. It builds on `alternera_plugin_wasm_framework`.
`guest/` holds two example modules in Rust, built into `priv/examples/`.

The user guide page is `docs/wasm_module.md`, the assistant's notes
`docs/guide.md`, and the internals chapter `docs/internals.adoc`.

## Licence

Licensed under the Apache License, Version 2.0 (`LICENSE`, `NOTICE`).
Alternera itself, the proxy this package plugs into, is under the Elastic
License 2.0.

The third-party software it bundles (the Rust crates compiled into the
example modules) is listed with its licences in
`priv/examples/THIRD_PARTY_NOTICES.txt`.
