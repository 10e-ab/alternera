#### Recipes
Whole pipelines for the common changes, each with a test that passes.
Copy the one that fits, change the names, host and values, and pass the
pipeline as text and the test as tests to check_pipeline_text, then to
save_pipeline_text. Read a plugin's topic only for what these do not show.
The first four are here in full; the index after them names the rest,
each read with topic recipe:<slug>, and get_pipeline_guide with query
finds the ones that fit a change.

A test: request is what the client sends, answers what the upstream
returns (default 200 {}), expectations what must then be true. From a
recorded exchange, `exchange: <id>` replaces request and answers
(get_pipeline_text with exchange_id writes that test for you).
Assertion types: request_header and request_url (what went upstream),
request_body, status_code, response_header, response_body (what the
client got). Operators: equals, contains, exists, not_exists;
response_body also not_contains.

##### Set a request header
Add or overwrite a header on the request before it goes upstream.
category: headers
labels: plugin=set, side=before, part=request_headers

```yaml
name: orders team header
host_pattern: api.shop.example
before:
  - id: add-team
    plugin: set
    configuration:
      values:
        - {to: {in: request_headers, name: X-Team}, value: shop}
implementation:
  - id: upstream
    type: upstream
```

```yaml
- name: sends X-Team shop upstream
  request: {method: GET, url: http://api.shop.example/orders/1}
  expectations:
    assertions:
      - {type: request_header, header_name: X-Team, operator: equals, value: shop}
```

##### Remove a response header
Take a header out of the upstream's answer before the client gets it.
category: headers
labels: plugin=rewrite, side=after, part=response_headers

```yaml
name: orders hide server
host_pattern: api.shop.example
implementation:
  - id: upstream
    type: upstream
after:
  - id: drop-server
    plugin: rewrite
    configuration:
      rewrites:
        - type: headers
          remove:
            - Server
```

```yaml
- name: the client gets no Server header
  request: {method: GET, url: http://api.shop.example/orders/1}
  answers:
    - {kind: upstream, status_code: 200, response_headers: [{name: Server, value: nginx}], response_body: '{"id":1}'}
  expectations:
    assertions:
      - {type: response_header, header_name: Server, operator: not_exists}
```

##### Remove a field from a JSON response
Leave a field out of a JSON body the upstream answers with.
category: body
labels: plugin=transform, side=after, part=response_body, body=json

The field is a dot path from the top of the body: `order.internal_id`
is the field inside `order`. Read the real body (the exchange, or the
test's answer) for where it sits. A body step needs the tenant's
body_transformations_enabled; off, the client gets a body_unavailable
error, which also lacks the field: so the test checks the status and a
field that stays.

```yaml
name: orders hide internal id
host_pattern: api.shop.example
implementation:
  - id: upstream
    type: upstream
after:
  - id: drop-internal-id
    plugin: transform
    configuration:
      actions:
        - {action: json_remove, field: order.internal_id}
```

```yaml
- name: the client gets no internal_id
  request: {method: GET, url: http://api.shop.example/orders/1}
  answers:
    - {kind: upstream, status_code: 200, response_headers: [{name: Content-Type, value: application/json}], response_body: '{"order":{"id":1,"internal_id":"x9","total":5}}'}
  expectations:
    assertions:
      - {type: status_code, operator: equals, value: 200}
      - {type: response_body, operator: not_contains, value: internal_id}
      - {type: response_body, operator: contains, value: '"total":5'}
```

##### Answer without the upstream
Answer the client from the pipeline itself, with no upstream call: a
maintenance page, a fixed reply.
category: answering
labels: plugin=respond, side=implementation, status=503

```yaml
name: maintenance
host_pattern: status.shop.example
implementation:
  - id: answer
    plugin: respond
    configuration:
      status: 503
      body: down for maintenance
```

```yaml
- name: answers 503 itself
  request: {method: GET, url: http://status.shop.example/anything}
  expectations:
    assertions:
      - {type: status_code, operator: equals, value: 503}
      - {type: response_body, operator: contains, value: down for maintenance}
```

<!-- index -->

##### Send requests to another host
Forward the requests a pipeline takes to another upstream host, and
optionally under a path prefix there.
category: routing
labels: plugin=rewrite, side=before, part=host path

```yaml
name: orders to staging
host_pattern: api.shop.example
before:
  - id: to-staging
    plugin: rewrite
    configuration:
      rewrites:
        - {type: rewrite_host, target_host: staging.shop.example}
        - {type: path, action: prefix, value: /v2}
implementation:
  - id: upstream
    type: upstream
```

```yaml
- name: forwards to staging under /v2
  request: {method: GET, url: http://api.shop.example/orders/1}
  expectations:
    assertions:
      - {type: request_url, operator: contains, value: staging.shop.example/v2/orders/1}
```

##### Copy a request value into a header
Send a query parameter (or another value of the request) upstream as a
header.
category: headers
labels: plugin=set, side=before, part=request_headers, from=query

A row with nothing to read and no default fails the step with
missing_value; the default keeps a request without the parameter going.

```yaml
name: orders customer header
host_pattern: api.shop.example
before:
  - id: customer-header
    plugin: set
    configuration:
      values:
        - to: {in: request_headers, name: X-Customer}
          from: {in: query, name: customer}
          default: anonymous
implementation:
  - id: upstream
    type: upstream
```

```yaml
- name: sends the customer parameter as X-Customer
  request: {method: GET, url: 'http://api.shop.example/orders?customer=c42'}
  expectations:
    assertions:
      - {type: request_header, header_name: X-Customer, operator: equals, value: c42}
```

##### Block a path or a method
Refuse requests to a path, or with a method: answer them with an error
instead of forwarding them.
category: auth
labels: plugin=fail, side=before, condition=path method, status=403

The pipeline's conditions pick the requests; a Fail step in before
stops them there with its type, message and status.

```yaml
name: orders no admin
host_pattern: api.shop.example
conditions:
  - {type: path, operator: starts_with, pattern: /admin}
before:
  - id: refuse-admin
    plugin: fail
    configuration:
      type: forbidden
      message: the admin API is not reachable here
      status: 403
implementation:
  - id: upstream
    type: upstream
```

```yaml
- name: refuses /admin with 403
  request: {method: DELETE, url: http://api.shop.example/admin/users/1}
  expectations:
    assertions:
      - {type: status_code, operator: equals, value: 403}
```

##### Rename a field in a JSON response
Give a field of a JSON body the upstream answers with another name.
category: body
labels: plugin=transform, side=after, part=response_body, body=json

The field and its new name are dot paths; within one object the key
keeps its place. A body step needs the tenant's
body_transformations_enabled.

```yaml
name: orders rename total
host_pattern: api.shop.example
implementation:
  - id: upstream
    type: upstream
after:
  - id: rename-total
    plugin: transform
    configuration:
      actions:
        - {action: json_rename, field: order.total, to: order.amount}
```

```yaml
- name: the client gets amount, not total
  request: {method: GET, url: http://api.shop.example/orders/1}
  answers:
    - {kind: upstream, status_code: 200, response_headers: [{name: Content-Type, value: application/json}], response_body: '{"order":{"id":1,"total":5}}'}
  expectations:
    assertions:
      - {type: response_body, operator: contains, value: '"amount":5'}
      - {type: response_body, operator: not_contains, value: total}
```

##### A private helper and its Call step
Share steps between pipelines: a private pipeline holds them and a Call
step runs them.
category: other
labels: plugin=call, private=true, side=before

A private pipeline matches no request; only a Call step (by
pipeline_name) or Lua pipeline.call runs it. Label it with its callers'
host and path [private]. Its own tests are call tests: `call:` gives the
parameters and context a caller passes, and `call_outcome` and
`call_result` check how the call ended and what it returned; the request
checks read the request as the call left it. Save the helper with its
call test first, then the caller with its test.

```yaml
name: shop client header
host_pattern: '*'
private: true
labels: {host: api.shop.example, path: '[private]'}
before:
  - id: client-header
    plugin: set
    configuration:
      values:
        - {to: {in: request_headers, name: X-Client}, value: shop-web}
```

```yaml
- name: the helper sets X-Client
  call: {parameters: {}}
  request: {method: GET, url: http://api.shop.example/orders/1}
  expectations:
    assertions:
      - {type: call_outcome, operator: equals, value: returned}
      - {type: request_header, header_name: X-Client, operator: equals, value: shop-web}
```

```yaml
name: orders with client header
host_pattern: api.shop.example
before:
  - id: shared-headers
    plugin: call
    configuration:
      pipeline_name: shop client header
implementation:
  - id: upstream
    type: upstream
```

```yaml
- name: the helper's header goes upstream
  request: {method: GET, url: http://api.shop.example/orders/1}
  expectations:
    assertions:
      - {type: request_header, header_name: X-Client, operator: equals, value: shop-web}
```

##### Set plugin settings once for the tenant
Give every step of a plugin the same value, a rate or a base URL, from
one place instead of in each step.
category: other
labels: plugin=configuration rate_limit, side=before, host=*, key=plugins

A Configuration step's plugins key sets other plugins' settings for the
requests its pipeline matches; a step that leaves such a setting empty
runs with it, and a step's own value wins. In a pipeline that matches
every host, runs first (priority 1) and Continues, it reaches every
request of the tenant, and an inner pipeline's Configuration step can
set its own. A required setting nothing fills fails the step with
not_configured. Save the defaults pipeline first, with its test.

```yaml
name: tenant defaults
host_pattern: '*'
priority: 1
before:
  - id: defaults
    plugin: configuration
    configuration:
      plugins:
        rate_limit: {requests: 100, per_seconds: 60}
implementation:
  - id: next
    type: continue
```

```yaml
- name: lets requests through
  request: {method: GET, url: http://api.shop.example/orders/1}
  expectations:
    assertions:
      - {type: status_code, operator: equals, value: 200}
```

```yaml
name: orders rate limit
host_pattern: api.shop.example
before:
  - id: per-address
    plugin: rate_limit
    configuration:
      key: ${client_ip}
implementation:
  - id: upstream
    type: upstream
```

```yaml
- name: the rate comes from the tenant defaults
  request: {method: GET, url: http://api.shop.example/orders/1}
  expectations:
    assertions:
      - {type: status_code, operator: equals, value: 200}
```
