// The OpenAPI 3.1 document's objects, for the editor's completion and hover
// (openapi_core.js): each object's fields, what each field holds and a line
// on what it is for. A field's `type` is one of
//   "string", "boolean", "number", "any"       a scalar (or anything);
//   "schema"                                   a JSON Schema (the JSON
//                                              Schema editor's knowledge);
//   an object's name ("Info")                  that object;
//   "map:<type>"                               a mapping of names to it;
//   "list:<type>"                              a list of it;
//   "ref:<components key>"                     a `$ref` to a component of
//                                              that kind (or a stored
//                                              schema, for "schemas");
// and `values` the ones it takes, when they are few. A map's `keys` are the
// names worth offering in it (status codes, media types).

const ref = (kind, what) => ({
  type: `ref:${kind}`,
  doc: `A reference to ${what} instead of writing it here: "#/components/${kind}/<name>".`,
});

const HTTP_METHODS = ["get", "put", "post", "delete", "options", "head", "patch", "trace"];

export const STATUS_KEYS = [
  ["200", "OK"],
  ["201", "Created"],
  ["202", "Accepted"],
  ["204", "No Content"],
  ["301", "Moved Permanently"],
  ["302", "Found"],
  ["304", "Not Modified"],
  ["400", "Bad Request"],
  ["401", "Unauthorized"],
  ["403", "Forbidden"],
  ["404", "Not Found"],
  ["405", "Method Not Allowed"],
  ["406", "Not Acceptable"],
  ["409", "Conflict"],
  ["410", "Gone"],
  ["412", "Precondition Failed"],
  ["413", "Content Too Large"],
  ["415", "Unsupported Media Type"],
  ["422", "Unprocessable Content"],
  ["429", "Too Many Requests"],
  ["500", "Internal Server Error"],
  ["501", "Not Implemented"],
  ["502", "Bad Gateway"],
  ["503", "Service Unavailable"],
  ["504", "Gateway Timeout"],
  ["default", "Any status not listed"],
  ["1XX", "Any informational status"],
  ["2XX", "Any success status"],
  ["3XX", "Any redirection status"],
  ["4XX", "Any client error status"],
  ["5XX", "Any server error status"],
];

export const MEDIA_TYPE_KEYS = [
  ["application/json", "JSON"],
  ["application/problem+json", "An RFC 9457 problem detail"],
  ["application/xml", "XML"],
  ["text/plain", "Plain text"],
  ["text/html", "HTML"],
  ["text/csv", "CSV"],
  ["application/x-www-form-urlencoded", "A URL-encoded form"],
  ["multipart/form-data", "A multipart form, with files"],
  ["application/octet-stream", "Bytes of any kind"],
  ["application/pdf", "PDF"],
  ["image/png", "PNG image"],
  ["image/jpeg", "JPEG image"],
  ["*/*", "Any media type"],
];

const HEADER_KEYS = [
  ["Location", "Where the created or moved resource is"],
  ["ETag", "The representation's version"],
  ["Last-Modified", "When the representation last changed"],
  ["Cache-Control", "How the response may be cached"],
  ["Retry-After", "When to try again"],
  ["Content-Disposition", "How to present the body, a file name"],
  ["X-Request-Id", "The request's id"],
  ["RateLimit-Limit", "The request quota"],
  ["RateLimit-Remaining", "Requests left in the quota"],
  ["RateLimit-Reset", "When the quota resets"],
];

const PATH_ITEM_FIELDS = {
  $ref: { type: "string", doc: "A path item defined elsewhere, which this one takes the fields of." },
  summary: { type: "string", doc: "A short summary of every operation on this path." },
  description: { type: "string", doc: "A description of every operation on this path (CommonMark)." },
  servers: { type: "list:Server", doc: "Servers for this path's operations, in place of the document's." },
  parameters: {
    type: "list:Parameter",
    doc: "Parameters every operation on this path takes; an operation can override one (same name and in).",
  },
};
for (const method of HTTP_METHODS) {
  PATH_ITEM_FIELDS[method] = { type: "Operation", doc: `The ${method.toUpperCase()} operation on this path.` };
}

const STYLES = ["matrix", "label", "simple", "form", "spaceDelimited", "pipeDelimited", "deepObject"];

export const OBJECTS = {
  OpenAPI: {
    openapi: {
      type: "string",
      values: ["3.1.0", "3.1.1"],
      doc: "The OpenAPI version the document is written to; 3.1 here.",
    },
    info: { type: "Info", doc: "The API's title, version and description. Required." },
    jsonSchemaDialect: {
      type: "string",
      values: ["https://spec.openapis.org/oas/3.1/dialect/base", "https://json-schema.org/draft/2020-12/schema"],
      doc: "The default $schema of the document's schemas.",
    },
    servers: { type: "list:Server", doc: "Where the API is served; the first is the default." },
    paths: { type: "Paths", doc: "The API's paths and their operations." },
    webhooks: { type: "map:PathItem", doc: "Requests the API may send to its consumers, by name." },
    components: { type: "Components", doc: "Reusable schemas, parameters, responses and more, for $ref." },
    security: {
      type: "list:SecurityRequirement",
      doc: "The security every operation needs unless it says otherwise; any one requirement in the list will do.",
    },
    tags: { type: "list:Tag", doc: "The tags operations use, with descriptions, in the order to show them." },
    externalDocs: { type: "ExternalDocs", doc: "More documentation elsewhere." },
  },

  Info: {
    title: { type: "string", doc: "The API's title. Required." },
    summary: { type: "string", doc: "A short summary of the API." },
    description: { type: "string", doc: "A description of the API (CommonMark)." },
    termsOfService: { type: "string", doc: "A URL of the API's terms of service." },
    contact: { type: "Contact", doc: "Who to contact about the API." },
    license: { type: "License", doc: "The API's license." },
    version: { type: "string", doc: "The version of this document (not of OpenAPI). Required." },
  },
  Contact: {
    name: { type: "string", doc: "The contact's name." },
    url: { type: "string", doc: "A URL for the contact." },
    email: { type: "string", doc: "The contact's email address." },
  },
  License: {
    name: { type: "string", doc: "The license's name. Required." },
    identifier: { type: "string", doc: "Its SPDX identifier (MIT, Apache-2.0); not with url." },
    url: { type: "string", doc: "A URL of the license; not with identifier." },
  },
  Server: {
    url: { type: "string", doc: "The server's URL; {name} stands for a variable. Required." },
    description: { type: "string", doc: "What the server is (production, staging)." },
    variables: { type: "map:ServerVariable", doc: "The URL's variables, by name." },
  },
  ServerVariable: {
    enum: { type: "list:string", doc: "The values it may take." },
    default: { type: "string", doc: "The value used when none is given. Required." },
    description: { type: "string", doc: "What the variable is." },
  },

  Paths: { $map: { type: "PathItem", keys: [["/", "A path, starting with /; {name} for a path parameter"]] } },
  PathItem: PATH_ITEM_FIELDS,

  Operation: {
    tags: { type: "list:string", doc: "Tags to group the operation by." },
    summary: { type: "string", doc: "A short summary of what the operation does." },
    description: { type: "string", doc: "A description of the operation (CommonMark)." },
    externalDocs: { type: "ExternalDocs", doc: "More documentation elsewhere." },
    operationId: { type: "string", doc: "A name for the operation, unique in the document." },
    parameters: {
      type: "list:Parameter",
      doc: "The operation's parameters; with the path's, of which it overrides one with the same name and in.",
    },
    requestBody: { type: "RequestBody", doc: "The request's body." },
    responses: { type: "Responses", doc: "The responses, by status. Required." },
    callbacks: { type: "map:Callback", doc: "Requests the API may send back about this operation, by name." },
    deprecated: { type: "boolean", doc: "The operation is to be left out of new use." },
    security: {
      type: "list:SecurityRequirement",
      doc: "The security this operation needs, in place of the document's; [] for none.",
    },
    servers: { type: "list:Server", doc: "Servers for this operation, in place of the path's or the document's." },
  },

  Parameter: {
    $ref: ref("parameters", "a parameter"),
    name: { type: "string", doc: "The parameter's name; for in: path, as in the path's {name}. Required." },
    in: {
      type: "string",
      values: ["query", "header", "path", "cookie"],
      doc: "Where it is: the query, a header, the path or a cookie. Required.",
    },
    description: { type: "string", doc: "What the parameter is (CommonMark)." },
    required: { type: "boolean", doc: "Whether it must be given; true for a path parameter." },
    deprecated: { type: "boolean", doc: "The parameter is to be left out of new use." },
    allowEmptyValue: { type: "boolean", doc: "A query parameter may be sent with no value." },
    style: { type: "string", values: STYLES, doc: "How its value is written: form for query, simple for path." },
    explode: { type: "boolean", doc: "An array or object is written as one parameter per item or field." },
    allowReserved: { type: "boolean", doc: "A query value may hold reserved characters as they are." },
    schema: { type: "schema", doc: "The value's schema; or content, not both." },
    example: { type: "any", doc: "An example value." },
    examples: { type: "map:Example", doc: "Examples by name; not with example." },
    content: { type: "map:MediaType", doc: "The value's media type and schema, one entry; or schema." },
  },

  RequestBody: {
    $ref: ref("requestBodies", "a request body"),
    description: { type: "string", doc: "What the body is (CommonMark)." },
    content: { type: "map:MediaType", doc: "The body's schema per media type. Required." },
    required: { type: "boolean", doc: "Whether the request must have a body." },
  },

  MediaType: {
    schema: { type: "schema", doc: "The body's schema." },
    example: { type: "any", doc: "An example body." },
    examples: { type: "map:Example", doc: "Example bodies by name; not with example." },
    encoding: { type: "map:Encoding", doc: "How a form's fields are written, by field name." },
  },
  Encoding: {
    contentType: { type: "string", doc: "The field's media type." },
    headers: { type: "map:Header", doc: "Headers of the field's part in a multipart body." },
    style: { type: "string", values: ["form", "spaceDelimited", "pipeDelimited", "deepObject"], doc: "How it is written." },
    explode: { type: "boolean", doc: "An array or object is written as one field per item." },
    allowReserved: { type: "boolean", doc: "The value may hold reserved characters as they are." },
  },

  Responses: { $map: { type: "Response", keys: STATUS_KEYS } },
  Response: {
    $ref: ref("responses", "a response"),
    description: { type: "string", doc: "What the response is. Required." },
    headers: { type: "map:Header", doc: "The response's headers, by name.", keys: HEADER_KEYS },
    content: { type: "map:MediaType", doc: "The body's schema per media type; none for no body." },
    links: { type: "map:Link", doc: "Operations the response leads on to, by name." },
  },

  Header: {
    $ref: ref("headers", "a header"),
    description: { type: "string", doc: "What the header is (CommonMark)." },
    required: { type: "boolean", doc: "Whether it is always sent." },
    deprecated: { type: "boolean", doc: "The header is to be left out of new use." },
    style: { type: "string", values: ["simple"], doc: "How its value is written; simple." },
    explode: { type: "boolean", doc: "An array or object is written item by item." },
    schema: { type: "schema", doc: "The value's schema; or content, not both." },
    example: { type: "any", doc: "An example value." },
    examples: { type: "map:Example", doc: "Examples by name; not with example." },
    content: { type: "map:MediaType", doc: "The value's media type and schema, one entry; or schema." },
  },

  Example: {
    $ref: ref("examples", "an example"),
    summary: { type: "string", doc: "A short summary of the example." },
    description: { type: "string", doc: "A description of the example (CommonMark)." },
    value: { type: "any", doc: "The example itself; or externalValue." },
    externalValue: { type: "string", doc: "A URL of the example; or value." },
  },

  Link: {
    $ref: ref("links", "a link"),
    operationRef: { type: "string", doc: "A reference to the operation linked to; or operationId." },
    operationId: { type: "string", doc: "The operationId of the operation linked to; or operationRef." },
    parameters: { type: "map:any", doc: "The linked operation's parameters, by name: values or expressions." },
    requestBody: { type: "any", doc: "The linked operation's body: a value or an expression." },
    description: { type: "string", doc: "What the link is." },
    server: { type: "Server", doc: "The server the linked operation is on." },
  },

  Callback: { $map: { type: "PathItem", keys: [["{$request.body#/callbackUrl}", "An expression for the URL"]] } },

  Components: {
    schemas: { type: "map:schema", doc: "Schemas by name, for $ref: #/components/schemas/<name>." },
    responses: { type: "map:Response", doc: "Responses by name." },
    parameters: { type: "map:Parameter", doc: "Parameters by name." },
    examples: { type: "map:Example", doc: "Examples by name." },
    requestBodies: { type: "map:RequestBody", doc: "Request bodies by name." },
    headers: { type: "map:Header", doc: "Headers by name." },
    securitySchemes: { type: "map:SecurityScheme", doc: "How callers authenticate, by name." },
    links: { type: "map:Link", doc: "Links by name." },
    callbacks: { type: "map:Callback", doc: "Callbacks by name." },
    pathItems: { type: "map:PathItem", doc: "Path items by name." },
  },

  SecurityScheme: {
    $ref: ref("securitySchemes", "a security scheme"),
    type: {
      type: "string",
      values: ["apiKey", "http", "mutualTLS", "oauth2", "openIdConnect"],
      doc: "The kind of scheme. Required.",
    },
    description: { type: "string", doc: "What the scheme is (CommonMark)." },
    name: { type: "string", doc: "apiKey: the header, query or cookie name." },
    in: { type: "string", values: ["query", "header", "cookie"], doc: "apiKey: where the key is." },
    scheme: {
      type: "string",
      values: ["basic", "bearer", "digest"],
      doc: "http: the Authorization scheme (RFC 9110).",
    },
    bearerFormat: { type: "string", doc: "http bearer: what the token is (JWT)." },
    flows: { type: "OAuthFlows", doc: "oauth2: the flows it supports." },
    openIdConnectUrl: { type: "string", doc: "openIdConnect: the URL of the provider's discovery document." },
  },
  OAuthFlows: {
    implicit: { type: "OAuthFlow", doc: "The implicit flow." },
    password: { type: "OAuthFlow", doc: "The resource owner password flow." },
    clientCredentials: { type: "OAuthFlow", doc: "The client credentials flow." },
    authorizationCode: { type: "OAuthFlow", doc: "The authorization code flow." },
  },
  OAuthFlow: {
    authorizationUrl: { type: "string", doc: "implicit, authorizationCode: the authorization URL." },
    tokenUrl: { type: "string", doc: "password, clientCredentials, authorizationCode: the token URL." },
    refreshUrl: { type: "string", doc: "The URL to refresh a token at." },
    scopes: { type: "map:string", doc: "The scopes, each with a description. Required; {} for none." },
  },

  // A security scheme's name and the scopes it needs ([] for none).
  SecurityRequirement: { $map: { type: "list:string", keys: [], securitySchemes: true } },

  Tag: {
    name: { type: "string", doc: "The tag's name. Required." },
    description: { type: "string", doc: "What the tag groups (CommonMark)." },
    externalDocs: { type: "ExternalDocs", doc: "More documentation elsewhere." },
  },
  ExternalDocs: {
    description: { type: "string", doc: "What is there." },
    url: { type: "string", doc: "Its URL. Required." },
  },
};
