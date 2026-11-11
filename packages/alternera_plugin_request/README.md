# alternera_plugin_request

The Request pipeline plugin: a step calls an HTTP or HTTPS service as a
proxy user of the tenant, through the proxy's forward side, and writes the
response's body, status and headers where its To rows say. It builds on
`alternera_plugin_sdk` alone and calls nothing of the proxy: the call goes
through `Plugin.Provisional.Outbound`, an auth profile's token through
`Plugin.Provisional.Credentials`, and the rest through `Plugin.Host`. It is
written in the plugin model, `call/3`, with `stoppable`, `run_in_task`,
`body_handles`, `exchange` and `writes_url`.

The plugin keeps its module name, `AlterneraProxy.Plugins.Request`, which
compiled pipelines name. It is shipped: `PluginRegistry` lists it in
`@shipped`. Its editor is the proxy's built-in one (`{:builtin, :request}`).
The behavioural tests run the plugin through the runner, the forward side
and the codecs, so they stay in the proxy's `test/` tree; `test/` here
checks the contract with the SDK's kit (`mix test`).

The user guide page is `lib/alternera_proxy/plugins/request/docs/user.md`
(`docs:`), the internals chapter `docs/internals.adoc`, included by
`docs/internals/plugins.adoc`.
