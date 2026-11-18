#### Large bodies
A script step in mode full_body holds the whole body in memory: up to
the tenant's body inspection cap (1 MiB unless set), or the pipeline's
body_max_bytes when that is larger; past it, over_limit decides (refuse
by default; warn holds every body whole, so a stream step does not
stream under it). For a body near that size, a JSON list whose elements each
change, use mode stream: the step gets the list one element at a time and
never holds it whole. For any smaller body, use full_body: it is simpler,
and it can change anything at once.

A stream script names the list with a `stream { from = … }` line at the
top. `each(item)` gets each element and returns what replaces it (nil
leaves it out). The keys around the list come to `head(h)`, those before
it, and `tail(t, stats, h)`, those after; a key neither returns is left
out. res.body is not available. get_pipeline_text with the exchange gives
the stream starter for the body's own keys in script_starters; start from
it.

##### Change every element of a large list
Change each element of a JSON list too large to hold whole, one
element at a time.
category: body
labels: plugin=script, side=after, part=response_body, body=json, mode=stream

```yaml
name: orders in EUR
host_pattern: api.shop.example
implementation:
  - id: upstream
    type: upstream
after:
  - id: add-currency
    plugin: script
    configuration:
      mode: stream
      source: |
        stream { from = "$.orders", as = "orders" }

        function each(item)
          return obj("id", item.id, "total", item.total, "currency", "EUR")
        end

        function tail(t, stats, h)
          return obj("count", merge(h, t).count)
        end
```

```yaml
- name: every order gets currency EUR, and count stays
  request: {method: GET, url: http://api.shop.example/orders}
  answers:
    - {kind: upstream, status_code: 200, response_headers: [{name: Content-Type, value: application/json}], response_body: '{"orders":[{"id":1,"total":5},{"id":2,"total":7}],"count":2}'}
  expectations:
    assertions:
      - {type: status_code, operator: equals, value: 200}
      - {type: response_body, operator: contains, value: '{"id":2,"total":7,"currency":"EUR"}'}
      - {type: response_body, operator: contains, value: '"count":2'}
```
