# alternera_plugin_rewrite

The Rewrite pipeline plugin: a step changes the head of the request before it
is forwarded (headers, path, query, host, protocol, the whole URL), or of the
response before it is returned (headers). It builds on `alternera_plugin_sdk`
alone and calls nothing of the proxy. It is written in the plugin model,
`call/3`, with `writes_url: true`.

The plugin keeps its module name, `AlterneraProxy.Plugins.Rewrite`, which
compiled pipelines name. It is shipped: `PluginRegistry` lists it in
`@shipped`. Its settings shape, a direction and a `rewrites` list, is read by
`AlterneraProxy.Plugins.Rewrite.Settings`; Transform reads the same shape with
a copy of its own, by decision (one plugin per package).

The step editor is the proxy's built-in Transform editor: `editor/0` returns
`{:builtin, :transform}`, so the package has no editor and does not depend on
`alternera_plugin_editor`. The behavioural tests run the plugin through the
pipelines, so they stay in the proxy's `test/` tree; `test/` here checks the
contract with the SDK's kit (`mix test`).

The user guide documents Rewrite in the proxy's `docs/user/pipelines.md` (a
core plugin, `UserDocs.Coverage`); the internals chapter is
`docs/internals.adoc`, included by `docs/internals/plugins.adoc`.
