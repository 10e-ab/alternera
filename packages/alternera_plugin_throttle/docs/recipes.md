##### Limit how many requests reach an upstream at once
Let only a few requests through to a fragile upstream at a time; the rest wait or get 429.
category: routing
labels: plugin=throttle, side=before, part=concurrency, status=429

A Throttle step in before takes a turn before the upstream call and its
Close in after gives it back. max_concurrent is how many run at once,
max_wait_ms how long a request waits for a turn before it is refused
with 429 (on_refusal fail) or skips to after (skip_to_after). A test
takes no turn, so it shows the pipeline still answers.

```yaml
name: erp throttle
host_pattern: erp.shop.example
before:
  - id: erp-turn
    plugin: throttle
    configuration:
      name: erp
      max_concurrent: 5
      max_wait_ms: 2000
implementation:
  - id: upstream
    plugin: upstream
after:
  - id: erp-turn-close
    plugin: close
    configuration:
      of: erp-turn
```

```yaml
- name: a request within the limit goes upstream
  request: {method: GET, url: http://erp.shop.example/stock/1}
  expectations:
    assertions:
      - {type: status_code, operator: equals, value: 200}
```
