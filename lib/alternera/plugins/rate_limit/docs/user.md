---
title: Rate limit
section: Pipeline plugins
order: 22
summary: Refuse a request at once when its client, or another key, is over a rate.
verified: "0.9.0"
---

A **Rate limit** step in a pipeline on the [**Pipelines**](app:/pipelines) page refuses a request at once when its key has sent more
than a rate allows: **Requests** (`requests`, 1 to 1,000,000) per **Per
seconds** (`per_seconds`, 1 to 3,600), with a **Burst** (`burst`) that may pass at once after a quiet spell (the requests' number
when left empty). It stands on the request side.

The **Key** (`key`, at most 256 bytes) says what is counted apart. It is `${client.ref}` by default,
one count per client that signed in: a client or a token subject. A
client that did not sign in has no client reference, and all of them share one
count; `${client_ip}` counts them by address instead. The key can be any
template, such as `${var.tenant}` to count per value of a header a Set step
read into a variable, or a fixed text to count every request the step sees
together. A key that resolves empty is one count that all such requests
share. The field suggests the references a key can read
([What a field suggests](pipelines.md#what-a-field-suggests)).

Over the rate, the step fails with the error type `rate_limited` and the
status `429`, and the answer the client gets carries `Retry-After` with the
seconds until the key may pass again. A try's catch or On error can answer
otherwise. With `on_refusal: skip_to_after`, set in YAML (the editor has
no field for it), the step answers that 429 itself, at once, as a Respond
step in Before does. A request the step refuses is never sent upstream.

Each step counts on its own, apart from every other step and from the
client's [usage plan](usage-plans.md), whose rate is counted at the site
before any pipeline runs. A preview, a dry run and a pipeline test count
nothing and pass. The rate is counted on each node of the installation on
its own. A step keeps counts for at most 100,000 keys on a node at a
time; past that, a key it has not seen yet is not counted until older
keys lapse, so a client sending a new key with every request cannot fill
the node's memory, nor shut other clients out. Such a client is never
held by a limit on that key anyway: each new key's first request passes.
Limit on something the client cannot choose (its client, its address) to
hold it.

```yaml
- id: per-client
  plugin: rate_limit
  configuration:
    requests: 10
    per_seconds: 1
    burst: 20
    key: ${client.ref}
```

## One rate for the tenant

**Requests**, **Per seconds** and **Burst** can come from a
[Configuration step's plugin settings](pipelines.md#plugin-settings)
instead of each step. A step that leaves them empty reads **From
Configuration** and runs with the rate the last Configuration step
before it set; a step's own value wins. To give every Rate limit step of
the tenant the same rate, set it in a pipeline that matches every host
and runs first, so that the others run inside it:

```yaml
name: tenant defaults
host_pattern: '*'
priority: 1
before:
  - id: defaults
    plugin: configuration
    configuration:
      plugins:
        rate_limit:
          requests: 100
          per_seconds: 60
implementation:
  - id: next
    type: continue
```

A pipeline inside it sets a rate of its own the same way, with a
Configuration step before its Rate limit steps. A step whose **Requests**
or **Per seconds** is still empty when it runs, because no Configuration
step set it, fails with the error type `not_configured`; saving a
pipeline warns about such a step when no Configuration step could set
it. A
Configuration step can set **Key** too, but only as fixed text or a
`{{NAME}}` variable, never a `${…}` template, so every request it
reaches shares one count; leave **Key** to the steps when each client
or address should count apart.
