---
title: Writing rules
section: Traffic control
order: 10
summary: Match requests with conditions and change what the proxy does with them.
---

A **rule** pairs a set of conditions with an action. When a request
matches the conditions, the action runs instead of, or in addition to,
plain forwarding.

## Conditions

Conditions look at the request the client sent. Several conditions on one
rule must all hold.

| Field    | Example value                | Notes                          |
|----------|------------------------------|--------------------------------|
| `url`    | `https://api.example.com/*`  | Wildcards and regexes allowed  |
| `method` | `POST`                       | Case-insensitive               |
| `header` | `X-Env: staging`             | Name and value                 |
| `query`  | `page=2`                     | Key and value                  |

## Actions

- **Mock** — answer from a stored response without contacting the
  upstream.
- **Rewrite** — change the target host, path or headers before
  forwarding.
- **Delay** — hold the response for a fixed time.
- **Spy** — forward unchanged and mark the exchange for a test.

## A rule as the engine sees it

Rules are compiled per tenant into a matching function. The compiled form
of a simple mock looks like this:

```elixir
defmodule Compiled.Rules.Tenant42 do
  def match(%{method: "GET", host: "api.example.com", path: "/v1/status"}) do
    {:mock, %{status: 200, headers: [{"content-type", "application/json"}], body: ~s({"ok":true})}}
  end

  def match(_request), do: :forward
end
```

Compilation happens when you save, so a rule applies to the next request
without a restart. The **Compilation status** panel shows the active
version and any rule that was refused.

## Order and versions

Rules are evaluated in priority order and the first match wins. Every
save creates a new version; an earlier version can be made active again
from the rule's history without editing anything.

Back to [getting started](getting-started.md#send-the-first-request).
