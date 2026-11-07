# alternera_plugin_guards

The Throttle and Circuit breaker pipeline plugins, and the gates they and the
proxy's Throttle and Circuit breaker containers share. It builds on
`alternera_plugin_sdk` and calls nothing of the proxy.

The plugins keep their module names, `AlterneraProxy.Plugins.Throttle` and
`AlterneraProxy.Plugins.CircuitBreaker`, which compiled pipelines name. Both
are shipped: `PluginRegistry` lists them in `@shipped`, and a build without
this package is not a supported build, because the containers need its gates.

The gates are `AlterneraProxy.Plugins.Guards.Gate`: one process per tenant and
name under the package's own `Registry` and `DynamicSupervisor`, started by
its application. The proxy reaches them through `Pipelines.Guards`, a behaviour
it declares and this package implements without naming it (the package does
not depend on the proxy); `config :alternera_proxy, :guards, …` names the
module, and the proxy checks it at boot.

The step editor is `AlterneraProxy.Plugins.Guards.Editor`, a LiveComponent on
`alternera_plugin_editor`, and `editor/0` returns it. The behavioural tests run
the plugins and the containers through the pipelines, so they stay in the
proxy's `test/` tree; `test/` here checks the contract with the SDK's kit and
the gates on their own (`mix test`).

The user guide pages are `docs/throttle.md` and `docs/circuit_breaker.md`
(`docs:`), the internals chapter `docs/internals.adoc`, included by
`docs/internals/plugins.adoc`.
