# alternera_plugin_validate_api

The Validate API definition pipeline plugin and its step editor. It builds
on `alternera_plugin_sdk` and `alternera_plugin_editor` and calls nothing
of the proxy.

The step names one of the tenant's API definitions; its `api_definition`
settings field is marked `api_definition: true`, so the proxy hands
`init/1` the definition compiled when the pipeline is prepared
(`AlterneraProxy.Plugin.schema_field`). `AlterneraProxy.Plugins.ValidateApi.Check`
finds the operation and checks the message; the SDK's
`AlterneraProxy.Plugin.Provisional.JsonSchema` checks each schema.

The step editor is `AlterneraProxy.Plugins.ValidateApi.Editor`, a
LiveComponent on `alternera_plugin_editor`, and `editor/0` returns it. It
picks from the editor's `api_definitions`. The behavioural tests run the
step through the pipelines, so they stay in the proxy's `test/` tree;
`test/` here checks the contract with the SDK's kit (`mix test`).

The user guide page is `docs/validate_api.md` (`docs:`), the internals
chapter `docs/internals.adoc`, included by `docs/internals/plugins.adoc`.
