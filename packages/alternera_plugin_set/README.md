# alternera_plugin_set

The Set pipeline plugin: each row of a step writes one place of the exchange,
from another place or from a value held in the step. It builds on
`alternera_plugin_sdk` and `alternera_plugin_editor` and calls nothing of the
proxy. It is written in the plugin model, `call/3`, and its signature comes
from its settings schema's roles.

The plugin keeps its module name, `AlterneraProxy.Plugins.Set`, which compiled
pipelines name. It is shipped: `PluginRegistry` lists it in `@shipped`.

The step editor is `AlterneraProxy.Plugins.Set.Editor`, a LiveComponent on
`alternera_plugin_editor`, and `editor/0` returns it. The behavioural tests run
the plugin through the pipelines, so they stay in the proxy's `test/` tree;
`test/` here checks the contract with the SDK's kit (`mix test`).

The user guide page is `lib/alternera_proxy/plugins/set/docs/user.md`
(`docs:`), the internals chapter `docs/internals.adoc`, included by
`docs/internals/plugins.adoc`.
