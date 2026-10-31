# alternera_plugin_map

The Map pipeline plugin, which maps a JSON body to a new shape with a list of
fields. It builds on `alternera_plugin_sdk` and calls nothing of the proxy.

Map is experimental: `AlterneraProxy.Plugins` keeps it in `@experimental`, so
it is installed only while `:experimental_plugins` is set.

The step editor is `AlterneraProxy.Plugins.Map.Editor`, a LiveComponent on
`alternera_plugin_editor`, and `editor/0` returns it. The tests run the plugin
through the pipelines, so they stay in the proxy's `test/` tree.

The internals chapter is `docs/internals.adoc`, included by
`docs/internals/plugins.adoc`.
