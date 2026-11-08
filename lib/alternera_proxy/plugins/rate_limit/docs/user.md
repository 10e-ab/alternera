---
title: Rate limit
section: Pipeline plugins
order: 22
summary: Refuse a request at once when its caller, or another key, is over a rate.
verified: "0.1.0"
---

A **Rate limit** step in a pipeline on the [**Pipelines**](app:/pipelines) page refuses a request at once when its key has sent more
than a rate allows: **Requests** per **Per seconds** (up to an hour), with
a **Burst** that may pass at once after a quiet spell (the requests' number
when left empty). It stands on the request side.

The **Key** says what is counted apart. It is `${caller.key}` by default,
one count per caller that signed in: a proxy user or a token subject. A
caller that did not sign in has no caller key, and all of them share one
count; `${client_ip}` counts them by address instead. The key can be any
template, such as `${var.tenant}` to count per value of a header a Set step
read into a variable, or a fixed text to count every request the step sees
together. A key that resolves empty is one count that all such requests
share. The field suggests the references a key can read
([What a field suggests](pipelines.md#what-a-field-suggests)).

Over the rate, the step fails with the error type `rate_limited` and the
status `429`, and the answer the client gets carries `Retry-After` with the
seconds until the key may pass again. A try's catch or On error can answer
otherwise. A request the step refuses is never sent upstream.

Each step counts on its own, apart from every other step and from the
caller's [usage plan](usage-plans.md), whose rate is counted at the site
before any pipeline runs. A preview, a dry run and a pipeline test count
nothing and pass. The rate is counted on each node of the installation on
its own.

```yaml
- id: per-caller
  plugin: rate_limit
  configuration:
    requests: 10
    per_seconds: 1
    burst: 20
    key: ${caller.key}
```
