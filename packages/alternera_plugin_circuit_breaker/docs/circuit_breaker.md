---
title: Circuit breaker
section: Pipeline plugins
order: 24
summary: Stop sending whole exchanges to a partner that keeps failing, from a step in Before until its Close in After.
verified: "0.9.0"
---

A **Circuit breaker** step in Before on the [**Pipelines**](app:/pipelines)
page stops the rest of the exchange from reaching a partner that keeps
failing. The request asks the named breaker for a pass there; while the
circuit is open it is refused at once and nothing behind the step runs. Its
**Close** in After counts how the exchange went. Everything between the two
runs inside: the steps after it in Before, the Implementation (the next
pipeline, the upstream, or the pipeline's own steps), and the After steps
above the Close. To guard only the outbound calls of some steps instead, put
them in a
[Circuit breaker container](pipelines.md#throttle-and-circuit-breaker).

It takes the container's settings:

- **Failures** (`failures`, 1 to 1,000; 5 by default): failed exchanges in a row that
  open the circuit. **Counts as a failure** (`on`) lists what fails one:
  `5xx`, `4xx`, `connection`, `timeout`, `unavailable` and `tls`; `5xx`,
  `connection` and `timeout` by default. Any other answer is a success and
  starts the count again.
- **Open for (ms)** (`open_ms`, 100 to 3,600,000; 30 s by default): while it is open, every request
  is refused `circuit_open` at the step.
- **Trial calls** (`trial_calls`, 1 to 100; 1 by default): when the time is up, that
  many exchanges go through. A trial that succeeds closes the circuit; one
  that fails opens it again. A request that arrives while the trials are
  out is refused `circuit_open`, with a `Retry-After` of one second.
- **Name** (`name`, at most 100 characters): steps and containers with the same name share one
  circuit across the tenant's pipelines. A step without a name has its own.
  Each [environment](variables-and-auth-profiles.md#environments) has its own circuit under
  a name: failures in QA never open Prod's.
  The field suggests the names circuit breakers already use, in this
  pipeline and the tenant's others, each saying where.

The state is kept in memory on each proxy instance, and a restart closes the
circuit. When a circuit opens, half-opens or closes, the proxy logs it, a
warning when it opens.

**On refusal** (`on_refusal`) says what a refused request does. **Fail**
(`fail`), the default, fails `circuit_open`: a try around the step or On error can answer, and with
nothing catching it the client gets 503 with a `Retry-After` header saying
when the circuit's open time ends. **Skip to After** (`skip_to_after`) answers that 503 itself
and skips to After: the Implementation and the After steps above the Close
are skipped, and the steps below the Close run on the answer, as they run on
any other.

The Close counts the status the Implementation answered, as it reached
After: an After step that rewrites the status does not hide a partner's
failure, wherever it stands. An upstream that fails counts as a failure. An
exchange that ends before the Close, such as a client that hangs up or a
step that answers, counts as neither. In a choice, only the branch that
holds the step asks for a pass; on the other paths its Close does nothing. A
preview, a dry run and a pipeline test count nothing.

## The step and its Close

The step pairs with its Close as a [Throttle step](plugin-throttle.md#the-step-and-its-close)
does: it stands in Before, not in a For each or a cache container, with an
id; its Close stands at the top level of After, the Closes of several such
steps in the reverse order of their steps; and the editor adds, removes,
renames and reorders the two together. "Circuit breaker: the rest of the
exchange" in the Add step menu adds both.

Put the Circuit breaker step before a Throttle step, so an open circuit
refuses at once instead of after a wait for a turn, and after a Response
cache step, so a hit is answered even while the circuit is open. The save
warns about the other order.

```yaml
before:
  - plugin: circuit_breaker
    id: erp-breaker
    configuration:
      name: erp
      failures: 5
      open_ms: 60000
  - plugin: throttle
    id: erp-turn
    configuration:
      name: erp
      max_concurrent: 5
implementation:
  - type: upstream
after:
  - plugin: close
    id: erp-turn-close
    configuration:
      of: erp-turn
  - plugin: close
    id: erp-breaker-close
    configuration:
      of: erp-breaker
```
