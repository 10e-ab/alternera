# alternera_plugin_script

The Script pipeline plugin: a step runs a Lua script (Luerl, in a sandboxed
process with time and memory limits) that reads the exchange and writes one
place of it, and may call other pipelines of the tenant with
`pipeline.call`. It builds on `alternera_plugin_sdk` and
`alternera_plugin_editor` and calls nothing of the proxy. It is written in
the plugin model, `call/3`: its signature comes from what the script's text
reads (`Script.Reads`), and a Stream script (one that defines `each`) maps
the records of a JSON array or an XML document as the body passes, through
`Plugins.Script.Filter` (`Plugin.BodyFilter`).

The plugin keeps its module name, `AlterneraProxy.Plugins.Script`, which
compiled pipelines name. It is shipped: `PluginRegistry` lists it in
`@shipped`. The proxy's supervision tree starts its processes:
`Script.Cache` (prepared Lua states), `Script.ReaperTable` and
`Script.Reaper` (the calls in flight). The proxy's own Lua (mock scripts,
test validations) uses `Script.Reads`, `Script.Sandbox`, `Script.Lua` and
`Script.Settings`.

The step editor is `AlterneraProxy.Plugins.Script.Editor`, a LiveComponent on
`alternera_plugin_editor`, and `editor/0` returns it. Its code area uses the
proxy's `LuaEditor` hook. The behavioural tests run the plugin through the
pipelines, the sandbox's limits and the codecs, so they stay in the proxy's
`test/` tree; `test/` here checks the contract with the SDK's kit
(`mix test`).

The user guide page is `lib/alternera_proxy/plugins/script/docs/user.md`
(`docs:`), the model's brief `lib/alternera_proxy/plugins/script/docs/brief.md`,
the internals chapter `docs/internals.adoc`, included by
`docs/internals/plugins.adoc`.
