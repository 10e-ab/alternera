---
title: Response cache
section: Pipeline plugins
order: 25
summary: Cache the response of the rest of the exchange, whatever makes it, from a step in Before until its Close in After.
verified: "0.9.0"
---

A **Response cache** step in Before on the [**Pipelines**](app:/pipelines)
page caches the response of the rest of the exchange, whatever makes it:
the upstream, the next pipeline through Continue, or the pipeline's own
steps. Add it to Before ("Response cache: the rest of the exchange" in
the Add step menu); the editor adds
its **Close** to After with it, as for a
[Throttle or Circuit breaker step](plugin-throttle.md#the-step-and-its-close),
and keeps the two together the same way.

* **A hit** answers at once with the stored response, with an `Age`
  header, and skips to After below the Close: the Implementation and
  the After steps above the Close do not run, the steps below it run on
  the stored response as on any other. The recorded exchange says it was
  answered from the cache.
* **A miss** runs on: the Implementation answers, the After steps above
  the Close run, and the Close keeps the response as it reached it, with
  the headers and status those steps left. The steps below the Close run
  on every response, hit or miss, so put there what must differ per
  request (a request id, a log line), and above it what every hit may
  share.
* A step that works on the response body cannot stand above the Close:
  the stored body is the one the Implementation answered, so a body
  change there would reach the client on the miss but not on a hit. The
  save says so; put body steps below the Close.
* Its settings are the
  [response cache](caching-and-store.md#the-response-cache) container's:
  **Key** (`key`; left empty, the method and full URL; it may read the
  request, variables and the outputs of the steps before it, not the
  body), **TTL (seconds)** (`ttl`), **Store** (`store`), **Wait (ms)**
  (`wait_ms`), **Skip the lookup when** (`skip_lookup_when`), **Keep only
  when** (`store_when`, which reads the response as it reaches the
  Close), the **Response rules** (`response`) and the limits (`limits`). The
  Close has no settings of its own. The Key suggests the references it
  can read and the Store the tenant's stores
  ([What a field suggests](pipelines.md#what-a-field-suggests)).
* **On miss** (`on_miss`) says what a miss does. **Run on** (`run`), the
  default, goes to the Implementation. **Fail (cache_miss, 504)** (`fail`)
  fails `cache_miss` at once, without
  waiting for a request that is filling the entry: a try around the step
  or On error can answer, and with nothing catching it the client gets
  504, as a cache answers a request for `only-if-cached` it cannot serve.
  Use it for a pipeline that may only answer from what another fills, or
  to keep a fragile partner out of reach.
* Requests that miss while another is fetching wait at the step for its
  entry, up to **Wait (ms)**, and on its arrival skip to After as a hit does;
  a wait that runs out runs on uncached.
* With **Add X-Cache-Status** (`status_header` under `response`), the Close writes `miss` or `bypass` on
  the response as it reaches it, so the steps below the Close see it, and
  a hit carries `hit`.

Put the Response cache step before a Throttle or Circuit breaker step,
so a hit neither waits for a turn nor is refused while the circuit is
open; the save warns about the other order.

```yaml
before:
  - plugin: response_cache
    id: catalog
    configuration:
      ttl: 60
      response:
        status_header: true
implementation:
  - type: upstream
after:
  - id: strip
    plugin: rewrite
    configuration:
      rewrites:
        - type: headers
          remove:
            - Server
  - plugin: close
    id: catalog-close
    configuration:
      of: catalog
  - id: request-id
    plugin: set
    configuration:
      values:
        - to:
            in: response_headers
            name: X-Request-Id
          from:
            in: request_headers
            name: X-Request-Id
```

The stored response has no `Server` header: the step above the Close
removed it before the Close kept it, and a hit does not run that step
again. `X-Request-Id`, below the Close, is copied from each request to
its own response, hit or miss.

In a [preview](pipelines.md#previewing-against-the-recorded-exchange),
the step reads the stored entries, so a request already cached shows as
a hit; a preview never stores an entry. **Ignore cached entries** runs
the preview as a miss, and **Clear cached responses** empties the
stores of the pipeline's response caches on this proxy instance, which
live traffic then misses too. A pipeline test reads and writes a store
of its own.
