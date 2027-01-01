# alternera_json_schema

The JSON Schema check, `Alternera.JsonSchema`: a library, not a plugin.
The Validate JSON and Validate API definition packages use it, and so does
the proxy (the schema registry, a pipeline's declared parameters, the API
drift report and examples, the `json_schema` test assertions).

It reads 2020-12 and draft 7 with `jsv` and drafts 4 and 6 with
`json_xema`, compiles each distinct schema once, and answers errors that
never show a value. It builds on `alternera_plugin_sdk`, for its JSON
documents and its cache, and calls nothing of the proxy.

It lives in the proxy's repository and is not published to Hex. The plugin
packages here name it by path; a package that is to be published can only
depend on it once it is published as well.

`test/` checks it with no proxy around (`mix test`). The tests that need
the proxy's cache table stay in the proxy's `test/alternera/`. The
internals chapter is `docs/internals.adoc`, included by
`docs/internals/plugins.adoc`.
