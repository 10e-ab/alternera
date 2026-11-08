##### Refuse a request whose JSON body does not match a schema
Check a request's JSON body against a JSON Schema and answer 400 when it does not match.
category: body
labels: plugin=validate, side=before, part=request_body, body=json, status=400

The step fails with type validation when the body does not match or is
not JSON; On error answers with the error's status (400 for a request
body) and its message, which names where the body failed and never
quotes it. A body step needs the tenant's body_transformations_enabled.

```yaml
name: orders validate
host_pattern: api.shop.example
conditions:
  - {type: method, operator: equals, value: POST}
before:
  - id: check-order
    plugin: validate
    configuration:
      schema:
        type: object
        required: [sku, quantity]
        properties:
          sku: {type: string}
          quantity: {type: integer, minimum: 1}
implementation:
  - id: upstream
    plugin: upstream
on_error:
  - id: refuse
    plugin: respond
    configuration:
      status: '${error.status}'
      body: '${error.message}'
```

```yaml
- name: a body without a quantity is refused with 400
  request: {method: POST, url: http://api.shop.example/orders, headers: [{name: Content-Type, value: application/json}], body: '{"sku":"A-1"}'}
  expectations:
    assertions:
      - {type: status_code, operator: equals, value: 400}
      - {type: response_body, operator: contains, value: quantity}
- name: a body that matches goes upstream
  request: {method: POST, url: http://api.shop.example/orders, headers: [{name: Content-Type, value: application/json}], body: '{"sku":"A-1","quantity":2}'}
  expectations:
    assertions:
      - {type: status_code, operator: equals, value: 200}
```
