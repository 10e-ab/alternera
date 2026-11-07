# alternera_plugin_response_cache

The Response cache pipeline plugin and its step editor. It builds on
`alternera_plugin_sdk` and `alternera_plugin_editor` and calls nothing of
the proxy.

The plugin keeps its module name, `AlterneraProxy.Plugins.ResponseCache`,
which compiled pipelines name. It is shipped: `PluginRegistry` lists it in
`@shipped`.

The cache itself is the proxy's: the step answers
`AlterneraProxy.Plugin.Provisional.ResponseCache.look_up/1` of the config its
`init/1` builds, and the proxy's runner looks the request up, leads the
single flight, answers a hit and fills the entry at the step's Close, as for
the cache container around Upstream. `cache_settings/1` is what makes it a
response cache step to the proxy. The step's settings are checked against
the flow with `flow_errors/2` (`AlterneraProxy.Plugin.Provisional.Checks`),
through the proxy's own cache vocabulary.

The step editor is `AlterneraProxy.Plugins.ResponseCache.Editor`, a
LiveComponent on `alternera_plugin_editor`, and `editor/0` returns it; it
draws its conditions with `AlterneraProxy.Plugin.Editor.Conditions`. The
behavioural tests run the step through the pipelines, so they stay in the
proxy's `test/` tree; `test/` here checks the contract with the SDK's kit
(`mix test`).

The user guide page is `docs/response_cache.md` (`docs:`), the internals
chapter `docs/internals.adoc`, included by `docs/internals/plugins.adoc`.
