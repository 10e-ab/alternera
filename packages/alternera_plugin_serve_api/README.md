# alternera_plugin_serve_api

The Serve API definition pipeline plugin and its step editor. It builds on
`alternera_plugin_sdk` and `alternera_plugin_editor` and calls nothing of
the proxy.

The step names one of the tenant's API definitions; its `api_definition`
settings field is marked `api_definition: :document`, so the proxy hands
`init/1` the definition's whole document when the pipeline is prepared
(`AlterneraProxy.Plugin.schema_field`), and the step answers the request
with it as JSON or YAML.

The step editor is `AlterneraProxy.Plugins.ServeApi.Editor`, a
LiveComponent on `alternera_plugin_editor`, and `editor/0` returns it. It
picks from the editor's `api_definitions`. The behavioural tests run the
step through the pipelines, so they stay in the proxy's `test/` tree;
`test/` here checks the contract with the SDK's kit (`mix test`).

The user guide page is `docs/serve_api.md` (`docs:`), the internals
chapter `docs/internals.adoc`, included by `docs/internals/plugins.adoc`.
