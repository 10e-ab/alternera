# alternera_plugin_validate

The Validate JSON pipeline plugin, its JSON Schema checks and its step
editor. It builds on `alternera_plugin_sdk`, `alternera_plugin_editor` and
`json_xema` (JSON Schema drafts 4, 6 and 7) and calls nothing of the proxy.

The plugin keeps its module name, `AlterneraProxy.Plugins.Validate`, which
compiled pipelines name, and its id, `validate`, which stored pipelines
name; only its display name says "Validate JSON". It is shipped:
`PluginRegistry` lists it in `@shipped`.

`AlterneraProxy.Plugins.Validate.JsonSchema` builds and checks a schema,
compiling each distinct schema once (`AlterneraProxy.Plugin.Provisional.Cache`).
The step answers what it writes for the proxy's secret analysis itself
(`writes/2`, `secret_references?/1`, `AlterneraProxy.Plugin.Provisional.Analysis`).

The step editor is `AlterneraProxy.Plugins.Validate.Editor`, a LiveComponent
on `alternera_plugin_editor`, and `editor/0` returns it. The behavioural
tests run the step through the pipelines, so they stay in the proxy's
`test/` tree; `test/` here checks the contract with the SDK's kit
(`mix test`).

The user guide page is `docs/validate.md` (`docs:`), the internals chapter
`docs/internals.adoc`, included by `docs/internals/plugins.adoc`.
