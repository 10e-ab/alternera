---
title: Throttle
section: Pipeline plugins
order: 23
summary: Make whole exchanges take turns, from a step in Before until its Close in After.
verified: "0.9.0"
---

A **Throttle** step in Before on the [**Pipelines**](app:/pipelines) page
makes the rest of the exchange take turns: the request waits there for a
turn of the named throttle and holds it until the step's **Close** in After
gives it back. Everything between the two runs inside the turn: the steps
after it in Before, the Implementation (the next pipeline, the upstream, or
the pipeline's own steps), and the After steps above the Close. Steps before
it in Before run outside the turn. To throttle only the outbound calls of
some steps instead, put them in a
[Throttle container](pipelines.md#throttle-and-circuit-breaker).

It takes the container's settings:

- **Calls** per **Period (ms)** (`calls`, 1 to 10,000, and `per_ms`, 1 to
  3,600,000, set together): no window of that length
  sees more exchanges start, whatever window the partner counts in.
- **Max at a time** (`max_concurrent`, 1 to 10,000): exchanges inside at
  the same time.
- **Max wait (ms)** (`max_wait_ms`, 0 to 300,000; 10 s by default, 0
  refuses at once): how long a request waits
  for its turn. One that gets none in time, or before the pipeline's own
  time runs out, is refused `throttled`.
- **Name** (`name`, at most 100 characters): steps and containers with the same name share their
  turns across the tenant's pipelines, so a partner reached through a whole
  exchange and through a Request step elsewhere sees one limit. A step
  without a name counts its own exchanges. Each
  [environment](variables-and-auth-profiles.md#environments) has its own turns under a name:
  requests in QA never wait for Prod's. The field suggests the names
  throttles already use, in this pipeline and the tenant's others, each
  saying where, so a step joins a throttle without misspelling its name.

A throttle needs calls per period, a cap at a time, or both. Requests wait
in the order they came. The count is kept in memory on each proxy instance:
with two instances, each allows the full limit, and a restart starts it
again.

**On refusal** (`on_refusal`) says what a refused request does. **Fail**
(`fail`), the default, fails `throttled`: a try around the step or On error can answer, and with
nothing catching it the client gets 429 with a `Retry-After` header saying
when to try again. **Skip to After** (`skip_to_after`) answers that 429 itself and skips to
After: the Implementation and the After steps above the Close are skipped,
and the steps below the Close run on the answer, as they run on any other.
Use it when those steps shape every answer the pipeline gives (headers, a
log line, your own error format); they can tell a refusal by its status.

The Close gives the turn back. An exchange that ends before the Close, such
as a client that hangs up or a step that answers, gives it back too. In a
choice, only the branch that holds the step takes a turn; on the other paths
its Close does nothing. A preview, a dry run and a pipeline test take no
turn.

## The step and its Close

The step stands in Before, but not in a For each or a cache container, and
needs an id, which its Close names. Its Close stands at the top level of
After. With several such steps (a Throttle, a
[Circuit breaker](plugin-circuit_breaker.md), a
[Response cache](plugin-response_cache.md)), the scopes
nest: the Closes stand in the reverse order of their steps, the one opened
last closing first, and the save refuses any other order. Other After steps
may stand between the Closes.

The editor keeps each pair together: adding the step ("Throttle: the rest of
the exchange" in the Add step menu) adds its Close at the place that order
asks for, removing the step or its Close removes both, renaming the step
renames what its Close closes, and moving the step in Before reorders the
Closes with it. A Close moves among the After steps but never past another
Close, nor into a container. Both carry the step's id as a badge, and each
card links to the other. The Text layout leaves the steps as typed; the save
says what is wrong there.

Put a Circuit breaker or a Response cache step before a Throttle step: what
they answer or refuse at once should not wait for a turn first. The save
warns about the other order.

```yaml
before:
  - plugin: throttle
    id: erp-turn
    configuration:
      name: erp
      max_concurrent: 5
      max_wait_ms: 2000
implementation:
  - type: upstream
after:
  - plugin: close
    id: erp-turn-close
    configuration:
      of: erp-turn
```
