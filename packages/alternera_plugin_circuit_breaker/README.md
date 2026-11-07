# alternera_plugin_circuit_breaker

The Circuit breaker pipeline plugin, and the gate it and the proxy's Circuit
breaker containers share. It builds on `alternera_plugin_sdk` and
`alternera_plugin_editor` and calls nothing of the proxy, nor the Throttle's
package: what the two plugins have in common is written out in each, by
decision.

The plugin keeps its module name, `AlterneraProxy.Plugins.CircuitBreaker`,
which compiled pipelines name. It is shipped: `PluginRegistry` lists it in
`@shipped`, and a build without this package is not a supported build, because
the containers need its gate.

The gate is `AlterneraProxy.Plugins.CircuitBreaker.Gate`: one
`Plugins.CircuitBreaker.Server` process per tenant and name under the package's
own `Registry` and `DynamicSupervisor`, started by its application. The proxy
reaches it through `Pipelines.Guards`, a behaviour it declares and this package
implements without naming it (the package does not depend on the proxy); the
`:circuit_breaker` key of `config :alternera_proxy, :guards, …` names the
module, and the proxy checks it at boot.

The step editor is `AlterneraProxy.Plugins.CircuitBreaker.Editor`, a
LiveComponent on `alternera_plugin_editor`, and `editor/0` returns it. The
behavioural tests run the plugin and the containers through the pipelines, so
they stay in the proxy's `test/` tree; `test/` here checks the contract with
the SDK's kit and the gate on its own (`mix test`).

The user guide page is `docs/circuit_breaker.md` (`docs:`), the internals
chapter `docs/internals.adoc`, included by `docs/internals/plugins.adoc`.
