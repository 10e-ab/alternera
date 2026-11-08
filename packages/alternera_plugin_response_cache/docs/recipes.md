##### Cache the answers to GET requests
Answer repeated GET requests from a cache instead of calling the upstream each time.
category: caching
labels: plugin=response_cache, side=before, part=response, method=GET

A Response cache step in before caches whatever the rest of the exchange
answers; its Close in after keeps the response as it reached it. The
first request misses and fills the entry (X-Cache-Status miss), the next
ones hit until the TTL runs out. Only the methods and statuses the
cache keeps are stored; GET 200 is kept by default.

```yaml
name: catalogue cache
host_pattern: api.shop.example
conditions:
  - {type: path, operator: starts_with, pattern: /products}
before:
  - id: catalogue
    plugin: response_cache
    configuration:
      ttl: 60
      response:
        status_header: true
implementation:
  - id: upstream
    plugin: upstream
after:
  - id: catalogue-close
    plugin: close
    configuration:
      of: catalogue
```

```yaml
- name: the first request misses and fills the cache
  request: {method: GET, url: http://api.shop.example/products/1}
  answers:
    - {kind: upstream, status_code: 200, response_headers: [{name: Content-Type, value: application/json}], response_body: '{"id":1}'}
  expectations:
    assertions:
      - {type: status_code, operator: equals, value: 200}
      - {type: response_header, header_name: X-Cache-Status, operator: equals, value: miss}
```
