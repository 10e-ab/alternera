# alternera_plugin_map

The Map pipeline plugin, which maps a JSON body to a new shape with a list of
fields. It builds on `alternera_plugin_sdk` and calls nothing of the proxy.

Map is experimental: `AlterneraProxy.Plugins` keeps it in `@experimental`, so
it is installed only while `:experimental_plugins` is set.

Two things stay in the proxy. The step editor is a LiveComponent built on the
proxy's web layer, `AlterneraProxyWeb.PipelinesLive.Plugins.MapEditor`, and
`editor/0` names it by id. The tests run the plugin through the pipelines, so
they stay in the proxy's `test/` tree.

The internals chapter is `docs/internals.adoc`, included by
`docs/internals/plugins.adoc`.
