The step names an API definition from the APIs tab under "api_definition"
and, as a rule, no version: it serves the definition's draft to preview
traffic and pipeline tests and its Active version to live traffic (the
one the active pipeline release took under release control).
"api_definition_version" is a rare override (a version range such as
"^1.4" picks a release; "draft" serves the stored definition, which a
pipeline release refuses). It answers the request with its whole OpenAPI document, the registry
schemas it refers to included under components.schemas and its base path
as servers: "format" "json" (the default, application/json) or "yaml"
(application/yaml). Before only; it answers instead of the upstream. Put
it in a pipeline of its own with a method condition GET and an exact path
such as /openapi.json on the API's hosts, so that the pipeline's sign-in,
release control and recording apply to the document as to the API.
