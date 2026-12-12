Migration guides: for a user who brings an integration from another
platform. Each maps that platform's pieces onto this proxy's, names the
recipe to copy for each mapping and lists what has no equivalent here.
Read the user's configuration piece by piece, map each piece with the
table, write the pipelines from the recipes, check them with
check_pipeline_text, and tell the user what has no equivalent instead of
leaving it out.

##### From another API gateway

A gateway configuration of services, routes, consumers and the plugins
or policies on them, mapped onto reverse sites, pipelines, clients
and usage plans.
platform: another API gateway
words: gateway, route, service, upstream, target, consumer, credential, plugin, policy, api key, key auth, jwt, acl, rate limiting, quota, request transformer, response transformer, cors, ip restriction, proxy cache, declarative configuration, mock

###### Concept map

| Their piece | Here | How |
|---|---|---|
| A service or upstream (where requests go) | A reverse site | The site's upstream scheme, host and port; one site per published hostname. A site is set up on the tenant page, not with a pipeline: tell the user which site to create. |
| A route (host, path, method) | A pipeline's host pattern and conditions | host_pattern for the host; a path condition (operator template for `/orders/{id}`) and a method condition. One pipeline per route that changes something; a route that only forwards needs no pipeline. |
| A route to another backend | A Rewrite step that changes the host | recipe:send_requests_to_another_host |
| A consumer | A client | Its groups stand in for the consumer's ACL groups. |
| Key authentication | A site's Sign-in, API key method | The site's Sign-in set to Required with API key ticked; Key header names a header other than Authorization. Keys are the clients' own (they start `alternera_ck_`): old keys cannot be imported, clients get new ones. |
| JWT or OAuth token validation | A site's Sign-in, token from a trusted issuer (Tokens page) | A trusted issuer per identity provider (JWT or introspection); scopes reach conditions as client scope. |
| An ACL plugin (allow or deny groups) | The pipeline's access block | access_groups on the pipeline: anyone else gets 403. |
| IP allow and deny lists | A Client IP condition and a Fail step | recipe:block_a_path_or_a_method, with a client IP condition in place of the path. |
| Rate limiting per consumer, quotas | A usage plan | A rate with a burst and a daily or monthly quota per client, on the client or the site. A limit by another key (a header, a path) in one pipeline: the rate_limit plugin. |
| Concurrency limits | The throttle plugin | recipe:throttle/limit_how_many_requests_reach_an_upstream_at_once |
| Request transformer (add, rename, remove headers or query parameters) | Set and Rewrite steps | recipe:set_a_request_header, recipe:copy_a_request_value_into_a_header |
| Response transformer | Set, Rewrite and Transform steps | recipe:remove_a_response_header, recipe:remove_a_field_from_a_json_response, recipe:rename_a_field_in_a_json_response |
| Request body validation | The validate plugin | recipe:validate/refuse_a_request_whose_json_body_does_not_match_a_schema |
| Proxy cache | The response_cache plugin | recipe:response_cache/cache_the_answers_to_get_requests |
| Circuit breaker | The circuit_breaker plugin | recipe:circuit_breaker/stop_calling_an_upstream_that_keeps_failing |
| CORS | A Respond step for OPTIONS and a Set step on the response | recipe:answer_without_the_upstream with a method condition OPTIONS, then recipe:set_a_request_header written to response_headers for the Access-Control-* headers. |
| A mock or fixed response | A Respond step, or a mock on the Tests page | recipe:answer_without_the_upstream |
| A custom plugin or script | A Script step (Lua) | Read get_pipeline_guide topic script first. |
| Shared policy fragments | A private pipeline and a Call step | recipe:a_private_helper_and_its_call_step |

###### No equivalent

- Spreading one route's requests over several targets, with weights or
  active health checks: a site has one upstream; a pipeline can pick a
  host by a condition, not balance load.
- A percentage split of traffic (canary): no built-in split.
- HTTP Basic sign-in of clients with a username and password at a site:
  clients sign in with an API key, a token or a client certificate.
- Importing the old platform's API keys: clients get new keys.
- Translating between protocols (a JSON API in front of a binary RPC
  service): none.
- A developer portal, API catalogue or billing: none.
- Shipping logs to an external collector from a plugin: exchanges are
  recorded and searched here instead.

##### From a hand-written reverse proxy configuration

A configuration file of server blocks, locations and directives, mapped
onto reverse sites, server certificates and pipelines.
platform: a hand-written reverse proxy configuration
words: server block, virtual host, listen, server name, location, proxy pass, upstream block, rewrite rule, return, add header, proxy set header, allow, deny, limit req, limit conn, proxy cache, ssl certificate, client max body size, error page

###### Concept map

| Their piece | Here | How |
|---|---|---|
| A server block or virtual host (listen, server name) | A reverse site and its hostnames | One site per set of hostnames; the listener ports are the proxy's own (8443 for TLS, 8080 for plain HTTP). Set up on the tenant page: tell the user which site to create. |
| A TLS certificate and key | A server certificate | Uploaded or generated on the tenant page and picked in the site. |
| A location with a proxy pass to one backend | The site's upstream | No pipeline needed while every location goes to the same backend. |
| A location that proxies to another backend | A pipeline with a path condition and a Rewrite of the host | recipe:send_requests_to_another_host |
| A rewrite rule (change the path) | A Rewrite step | get_pipeline_guide topic rewrite; a path condition picks the requests. |
| A redirect (return 301 or 302) | A Respond step with the status and a Location header | recipe:answer_without_the_upstream |
| A fixed answer (return 200 with a body) | A Respond step | recipe:answer_without_the_upstream |
| Setting a request header for the backend | A Set step | recipe:set_a_request_header, recipe:copy_a_request_value_into_a_header |
| Adding or hiding a response header | Set or Rewrite on the response | recipe:remove_a_response_header |
| Host header and forwarded headers | The site's Host Header Policy and Forward headers | Preserve or rewrite Host; X-Forwarded-For, -Proto and -Host are set by the site, not by a step. |
| allow and deny by address | A Client IP condition and a Fail step | recipe:block_a_path_or_a_method, with a client IP condition. |
| Blocking a path or a method | A Fail step | recipe:block_a_path_or_a_method |
| Request rate limits | A usage plan per client, or the rate_limit plugin by another key | A usage plan needs clients to sign in; rate_limit counts any key a template gives. |
| Connection limits | The site's Max connections, or the throttle plugin for one backend | recipe:throttle/limit_how_many_requests_reach_an_upstream_at_once |
| A response cache | The response_cache plugin | recipe:response_cache/cache_the_answers_to_get_requests |
| A body size limit | The pipeline's body_max_bytes | Over it the body steps refuse with 413. |
| A custom error page | An On error section with a Respond step | get_pipeline_guide topic sections, its On error part |

###### No equivalent

- Several backends behind one location with balancing and health
  checks: a site has one upstream.
- Serving static files from disk: the proxy serves no files.
- Per-location access logs in a format of their own: exchanges are
  recorded and searched here.
- Running a script language other than Lua inside the proxy.
- Sign-in with a username and password file (HTTP Basic) at a site:
  clients sign in with an API key, a token or a client certificate.

##### From a request collection

A collection of saved requests with environments, scripts, examples and
tests, mapped onto mocks, pipeline tests, variables and auth profiles.
platform: a request collection
words: collection, folder, request, environment, environment variable, pre-request script, test script, example response, mock server, auth helper, bearer token, http file

###### Concept map

| Their piece | Here | How |
|---|---|---|
| A saved request with an example response | A mock on the Tests page, or a Respond step | A mock answers requests that match it; recipe:answer_without_the_upstream when the answer belongs in a pipeline. |
| A mock server | Mocks, or a reverse site with no upstream whose pipelines answer | A site with no upstream answers 404 to what nothing answered. |
| An environment variable (base URL, ids) | A tenant variable | Referenced in a setting as {{NAME}}: get_pipeline_guide topic tenant_variables. |
| A secret in an environment (a key, a token) | A tenant secret ({{secret.NAME}}), or an auth profile | An Authorize step sends the auth profile's token: get_pipeline_guide topic authorize. |
| An auth helper (bearer token, API key header) | An Authorize step or a Set step | recipe:set_a_request_header for a fixed header. |
| A pre-request script that changes the request | Set, Rewrite or Script steps | recipe:copy_a_request_value_into_a_header; Script for values computed from several places. |
| A test script on the response | A pipeline test with assertions | Pass tests to check_pipeline_text: a request and its expected status, headers and body fields. |
| A folder of requests to one service | A pipeline per change, with conditions on the path | host_pattern and path conditions. |

###### No equivalent

- Running the collection's own scripts as written: they are rewritten as
  steps, or as a Lua Script.
- Collection runners and schedules that send the requests on their own:
  the proxy answers requests, it does not send a collection.
- Sharing a collection with a team as a file: export and import the
  tenant's pipelines and tests instead.
