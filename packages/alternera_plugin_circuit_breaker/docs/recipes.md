##### Stop calling an upstream that keeps failing
Refuse requests fast while an upstream keeps failing, and try it again after a while.
category: routing
labels: plugin=circuit_breaker, side=before, part=upstream, status=503

A Circuit breaker step in before counts the statuses the Implementation
answers; its Close in after reports them. After `failures` failures in a
row the circuit opens for `open_ms`, during which requests are refused
with 503 (on_refusal fail), then `trial_calls` requests are let through
to see whether the upstream recovered. A test counts nothing, so it
shows the pipeline still answers.

```yaml
name: payments breaker
host_pattern: pay.shop.example
before:
  - id: pay-circuit
    plugin: circuit_breaker
    configuration:
      name: payments
      failures: 5
      open_ms: 30000
      trial_calls: 1
implementation:
  - id: upstream
    plugin: upstream
after:
  - id: pay-circuit-close
    plugin: close
    configuration:
      of: pay-circuit
```

```yaml
- name: a request with the circuit closed goes upstream
  request: {method: GET, url: http://pay.shop.example/charges/1}
  expectations:
    assertions:
      - {type: status_code, operator: equals, value: 200}
```
