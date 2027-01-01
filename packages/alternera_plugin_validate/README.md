# alternera_plugin_validate

The Validate JSON pipeline plugin and its step editor. It builds on
`alternera_plugin_sdk`, `alternera_plugin_editor` and
`alternera_json_schema` and calls nothing of the proxy.

The plugin keeps its module name, `Alternera.Plugins.Validate`, which
compiled pipelines name, and its id, `validate`, which stored pipelines
name; only its display name says "Validate JSON". It is shipped:
`PluginRegistry` lists it in `@shipped`.

`Alternera.JsonSchema` (`alternera_json_schema`) builds and checks
a schema (2020-12 and drafts 4, 6 and 7), compiling each distinct schema
once; the proxy's `json_schema` test assertions use it too.
The step answers what it writes for the proxy's secret analysis itself
(`writes/2`, `secret_references?/1`, `Alternera.Plugin.Provisional.Analysis`).

The step editor is `Alternera.Plugins.Validate.Editor`, a LiveComponent
on `alternera_plugin_editor`, and `editor/0` returns it. The behavioural
tests run the step through the pipelines, so they stay in the proxy's
`test/` tree; `test/` here checks the contract with the SDK's kit
(`mix test`).

The user guide page is `docs/validate.md` (`docs:`), the internals chapter
`docs/internals.adoc`, included by `docs/internals/plugins.adoc`.
