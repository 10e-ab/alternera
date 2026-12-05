# ALTERNERA_WASM_RUNTIME=port or =wasmex picks the runtime the suite runs
# on; unset, the port runtime when its host program is in place
# (`mix alternera.wasm_host`), else wasmex (`Runtime.resolve/0`).
ExUnit.start(capture_log: true)
