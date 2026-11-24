# alternera_plugin_api_docs

The Serve API docs pipeline plugin and its step editor. It builds on
`alternera_plugin_sdk` and `alternera_plugin_editor` and calls nothing of
the proxy.

The step answers with a page that shows the tenant's API definitions as
browsable docs. Its `api_definitions` settings field is marked
`api_definition: :documents`, so the proxy hands `init/1` the documents
of the definitions it lists, or of all of them, when the pipeline is
prepared (`AlterneraProxy.Plugin.schema_field`).

The page runs Swagger UI from the package's own copy under
`priv/swagger-ui/` (`swagger-ui-bundle.js`, `swagger-ui.css`, with the
library's `LICENSE` and `NOTICE`), read when the package compiles, and
`priv/swagger-ui/init.js`, which is ours. To move to another version,
copy the two files from `swagger-ui-dist` (the proxy's `assets/` has the
same version for the API definition's Docs tab), with its licence files,
and change `@library_version` in `AlterneraProxy.Plugins.ApiDocs.Page`.

The step editor is `AlterneraProxy.Plugins.ApiDocs.Editor`. The
behavioural tests run the step through the pipelines, so they stay in
the proxy's `test/` tree; `test/` here checks the contract with the
SDK's kit (`mix test`).

The user guide page is `docs/api_docs.md` (`docs:`), the internals
chapter `docs/internals.adoc`, included by `docs/internals/plugins.adoc`.
