# alternera_plugin_transform

The Transform pipeline plugin: a step reads one value from its `source`, runs
its body actions on it (`replace`, `append`, `prepend`, `regex_replace`, and
the JSON actions) and writes the result to its `target`, both its direction's
whole body by default. It builds on `alternera_plugin_sdk` alone and calls
nothing of the proxy. It is written in the plugin model, `call/3`: its
signature comes from its settings schema's roles, and a step on its own body
streams through `Plugins.Transform.Filter` (`Plugin.BodyFilter`).

The plugin keeps its module name, `AlterneraProxy.Plugins.Transform`, which
compiled pipelines name. It is shipped: `PluginRegistry` lists it in
`@shipped`.

Its step editor is the proxy's built-in one (`editor/0` answers
`{:builtin, :transform}`), shared with Rewrite. The behavioural tests run the
plugin through the pipelines and the codecs, so they stay in the proxy's
`test/` tree; `test/` here checks the contract with the SDK's kit
(`mix test`).

The user guide documents it in the proxy's `docs/user/pipelines.md`; the
internals chapter is `docs/internals.adoc`, included by
`docs/internals/plugins.adoc`.
