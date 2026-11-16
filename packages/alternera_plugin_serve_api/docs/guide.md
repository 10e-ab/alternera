The step names an API definition from the APIs tab under "api_definition"
and the release under "api_definition_version" (a version range such as
"^1.4"; "draft", or none, serves the stored definition, which a pipeline
release refuses), and answers the request with its whole OpenAPI document, the registry
schemas it refers to included under components.schemas and its base path
as servers: "format" "json" (the default, application/json) or "yaml"
(application/yaml). Before only; it answers instead of the upstream. Put
it in a pipeline of its own with a method condition GET and an exact path
such as /openapi.json on the API's hosts, so that the pipeline's sign-in,
release control and recording apply to the document as to the API.
