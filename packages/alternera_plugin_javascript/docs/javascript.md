---
title: JavaScript
section: Pipeline plugins
order: 21
summary: Run a JavaScript script on the request or response body.
verified: "0.1.0"
---

A **JavaScript** step runs a script written in JavaScript that reads the
exchange and writes one place of it, as a [Script](plugin-script.md)
step does in Lua. Add one to a pipeline from
[**Pipelines**](app:/pipelines).

```yaml
- plugin: javascript
  configuration:
    source: |
      const order = JSON.parse(res.body)
      return JSON.stringify(order.items.map(item => ({ id: item.Id })))
```

## Choosing JavaScript or Script

Pick **Script** for most transforms: it streams large JSON arrays
record by record, works out from its text which bodies it needs, and
offers XML, dates and random values. Pick **JavaScript** when the logic
is already written in JavaScript, or the people who maintain the
pipeline know it better than Lua. Each run of a JavaScript step starts
an interpreter of its own, which costs more time per call than a Script
step.

## The source

The source is the body of a function, at most 64 KiB: `return` gives
the result, and an early `return` in a branch works. It is compiled
when you save, and a syntax error refuses the step with its line
(`JavaScript does not compile: line 3: SyntaxError: …`). The editor
checks the source as you type and marks the line under the source and
in its margin. **Format** lays the source out in the usual JavaScript
style. **Find in script** marks every match of what you type, as in the
[Script](plugin-script.md) editor. A new step starts with a script that returns its body as it is.

Everything runs synchronously, start to end, in a sandbox of its own:
no `import`, no `await` or promises that settle, no timers, no network,
no file system. A script cannot reach the proxy or another script: each
run starts from a clean interpreter, so a global it sets is gone on the
next request.

## What it returns

- A string replaces the target: the body (the whole body of its side
  by default, or where its **To** rows say), a header or a query
  parameter. For JSON, return `JSON.stringify(value)`.
- `{ body, contentType }`, an object with exactly those two strings,
  also sets the body's `Content-Type`.
- A variable target takes any JSON value: an object, a list, a number.
- Nothing (`return`, `undefined` or `null`) leaves the target as it was;
  the step shows as skipped.

Any other value for a body, header or query parameter fails the step
with `invalid_result`, and so does a value JSON cannot hold (a function,
a cycle) for a variable. Returning the body unchanged writes nothing,
byte for byte, even when the body is not valid UTF-8.

## What a script reads

The same globals as a Lua script, as plain objects:

| Global | What it holds |
|--------|---------------|
| `req` | The request: `req.headers` (names in lower case), `req.query`, `req.body`, `req.content_type`, and the facts a template reads: `req.path`, `req.method`, `req.request_id`, `req.timestamp`, `req.client_ip`, `req.client_cert`, `req.caller`, `req.path_params`, `req.allowed_methods`. On a response step, the request as it was forwarded, without its body |
| `res` | On a response step, the response: `res.headers`, `res.status`, `res.body`, `res.content_type`. `null` on a request step |
| `vars`, `context`, `steps`, `input` | As in [Script](plugin-script.md#what-a-script-reads) |
| `err` | In a catch or On error, the error being handled (`err.type`, `err.message`, `err.status`) |
| `outputs` | An empty object: each name the script sets (`outputs.order_id = 42`) is a named value its **To** rows write |

A body is a string: the bytes the proxy holds, decoded as UTF-8. It is
read when the script first reads `req.body` or `res.body`, not before.

## The body

At the top of the configuration, **Full body** or **Head only**:

- **Full body** (the default): the step holds its side's body, up to
  the tenant's limit, and the script reads it.
- **Head only**: the step runs on the head, before the body arrives,
  and holds none; `req.body` (or `res.body`) is `null`. Use it for a
  script that reads headers or variables and sets a header or a
  variable. A Head only step whose target is the whole body still
  replaces it, without having read it.

JavaScript does not stream: a script that only maps the records of a
large array still holds the whole body. Use Script's Stream mode for
that.

## Memory limit

Each run may use a bounded amount of memory, set under **Memory limit**:

- **Flat**: a fixed size, 4 MiB by default, enough for a script that
  decodes and encodes a JSON body up to about 300 KB.
- **Body ×**: a multiple of the body the step holds, for a step whose
  bodies vary widely in size. It starts at 12 ×, about what a script
  that decodes a JSON body and encodes it again needs.

Body × gives at least 8 MiB. Either way the limit is at most what the
node allows per call (128 MiB unless the operator changed it); the
editor says which. A run that needs more fails with `memory_limit`,
naming the setting, even when the script catches the error it gets; on
a Flat limit the message suggests Body × for bodies that vary. The step's summary shows the
memory a run used of its limit (`2 of 4 MiB`).

A run also stops at the step's time limit (the **Timeout** in the
step's Policy), failing with `timeout`; an endless loop ends there.

## Functions

| Function | What it does |
|----------|--------------|
| `store.get(store, key, fallback)` | The value, or `fallback` (`null` without one) when missing |
| `store.put(store, key, value, opts)` | `true`; `false` when `{ if_absent: true }` found the key there. `opts.ttl` in seconds |
| `store.update(store, key, opts)` | The new value; `false` when the key is missing and `create_if_missing` is not set. `opts` as the Store step's (`mode`, `by`, `value`, `initial`) |
| `store.delete(store, key)` | Whether a key was deleted |
| `store.list(store, opts)` | `{ entries, more }`: `entries` a list of `{ key, value, age }`, `more` true when more matched than `opts.limit` took; `opts.prefix` |
| `tenant.var("NAME")`, `tenant.secret("NAME")` | As in [Script](plugin-script.md#what-a-script-reads): a plain variable's value, a secret's reference |
| `pipeline.call("name", inputs)` | Runs another pipeline of the tenant and returns its result; `req`, `res` and `vars` are then what it left, its body included |
| `fail(type, message, status)` | Ends the script and fails the step with that error, as a [Fail](plugin-fail.md) step does |
| `log(...)`, `console.log(...)` | Writes a line to the proxy's log, at most 50 a run |

The store functions have the [Store step's](caching-and-store.md)
semantics. A failure the script does not handle fails the step with its
type (`store_value_too_large`, `store_invalid_value`, a called
pipeline's); a script handles one with `try`/`catch` and reads its type
as `e.type`:

```javascript
try {
  return String(store.update("counters", "hits", { mode: "increment", create_if_missing: true }))
} catch (e) {
  if (e.type === "store_full") return "0"
  throw e
}
```

A script that reads from a secret store is recorded as Script's are: see
[Secret stores](caching-and-store.md#secret-stores).

The rest is the language's own: `JSON.parse` and `JSON.stringify`,
`Math`, `Date` (in UTC), regular expressions, `Map` and `Set`,
`atob` and `btoa`. Script's `xml`, `random` with a seed, `uuid`,
`time.add` and `now` are not there yet.

## Errors

A thrown error the script does not catch fails the step with
`script_error` and its line: `line 3: TypeError: cannot read property
'id' of undefined`. A thrown value that is not an `Error` has no line
(`uncaught …`). Deep recursion is a `RangeError` the script may catch.
