#### Recipes
Whole pipelines for the common changes, each with a test that passes.
Copy the one that fits, change the names, host and values, and pass the
pipeline as text and the test as tests to check_pipeline_text, then to
save_pipeline_text. Read a plugin's topic only for what these do not show.

A test: request is what the client sends, answers what the upstream
returns (default 200 {}), expectations what must then be true. From a
recorded exchange, `exchange: <id>` replaces request and answers
(get_pipeline_text with exchange_id writes that test for you).
Assertion types: request_header and request_url (what went upstream),
request_body, status_code, response_header, response_body (what the
client got). Operators: equals, contains, exists, not_exists;
response_body also not_contains.

##### Set a request header before it goes upstream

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
    plugin: upstream
```

```yaml
- name: sends X-Team shop upstream
  request: {method: GET, url: http://api.shop.example/orders/1}
  expectations:
    assertions:
      - {type: request_header, header_name: X-Team, operator: equals, value: shop}
```

##### Remove a header from the response

```yaml
name: orders hide server
host_pattern: api.shop.example
implementation:
  - id: upstream
    plugin: upstream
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

##### Remove a field from a JSON response body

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
    plugin: upstream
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
