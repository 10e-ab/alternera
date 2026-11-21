# alternera_plugin_wasm_framework

What a pipeline step in a scripting language needs, apart from the
language: a WebAssembly runtime, the interface to a language's module,
the step's settings, host calls and results, the memory limit, and a test
kit. It holds no plugin. A language plugin is a package of its own that
ships its interpreter as one `.wasm` file and delegates its callbacks to
`AlterneraProxy.PluginWasmFramework.Language`.

It builds on `alternera_plugin_sdk` and `alternera_plugin_editor` and calls
nothing of the proxy.

- `PluginWasmFramework.Runtime`, `Runtime.Wasmex`: the runtime behaviour
  and its implementation, a fresh instance per call;
- `Runtime.Wasmex.Slots`: the node's limit on guests running at once,
  started by the package's application;
- `PluginWasmFramework.Modules`: compiled modules, once per node;
- `PluginWasmFramework.Frame`, `c_src/alternera_guest.h`: the guest
  interface, version 0, from both sides;
- `PluginWasmFramework.Language`: the step every language plugin runs;
- `PluginWasmFramework.HostCalls`: the host calls, with secret-store reads
  marked by the SDK's `Provisional.SecretReads`;
- `PluginWasmFramework.MemoryLimit`: the step's Memory limit setting;
- `PluginWasmFramework.Test`: the contract a language plugin keeps.

`test/` runs everything against a test guest written in C
(`test/guest/test_guest.c`, built by `test/guest/build.sh` with wasi-sdk
34.0 into `test/fixtures/test_guest.wasm`), with no proxy around
(`mix test`). The internals chapter is `docs/internals.adoc`, included by
`docs/internals/plugins.adoc`.
