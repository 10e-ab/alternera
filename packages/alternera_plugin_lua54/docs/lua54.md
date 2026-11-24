---
title: Lua 5.4
section: Pipeline plugins
order: 22
summary: Run a Lua 5.4 script on the request or response body.
verified: "0.1.0"
---

A **Lua 5.4** step runs a script written in Lua 5.4 that reads the
exchange and writes one place of it. It offers the API a
[Script](plugin-script.md) step offers (`json`, `obj`, `arr`, the
store, `pipeline.call`), on the Lua 5.4 language as its manual
describes it: integers that wrap at 64 bits, `goto`, the `//` and
bitwise operators, `utf8`, and numbers written as Lua 5.4 writes them.
Add one to a pipeline from [**Pipelines**](app:/pipelines).

```yaml
- plugin: lua54
  configuration:
    source: |
      local order = json.decode(res.body)
      return json.encode(map(order.items, function(item)
        return obj("id", item.Id)
      end))
```

## Choosing Lua 5.4 or Script

Pick **Script** for most transforms: it streams large JSON arrays
record by record, works out from its text which bodies it needs, reads
a large JSON body a part at a time, and offers XML and dates. Pick
**Lua 5.4** when a script is written for Lua 5.4, or needs what Script's
Lua 5.3 lacks: `goto`, the `\z` escape, a script that relies on how
Lua 5.4 writes a number or on 64-bit integer wrap. A [JavaScript](plugin-javascript.md)
step is the choice for logic already written in JavaScript.

What differs from Script:

- Numbers print as Lua 5.4 prints them: `tostring(1e15)` is `1e+15`,
  `string.format("%g", 100)` is `100`. `json.encode` writes them as
  Script does (`1.0e15`).
- An error a script does not catch reads as Lua 5.4 words it, with
  the line Script gives (`line 3: attempt to index a nil value (local
  'order')`).
- A `fail` or a store error can be caught with `pcall`; the error is a
  table with `type` and `message` (see [Errors](#errors)).
- A script over its memory limit fails with `memory_limit`, not
  `script_error`.
- `log(...)` writes to the proxy's log.
- There is no record mode (`each`, `stream`), and the editor does not
  rename variables or check the names a script writes to `outputs`.

## The source

The source is a Lua chunk, at most 64 KiB: `return` gives the result.
It is compiled when you save, and a syntax error refuses the step with
its line (`Lua 5.4 does not compile: line 3: <name> expected near
'='`). The editor checks the source as you type and marks the line
under the source and in its margin. **Format** lays the source out in
the usual Lua style. **Find in script** marks every match of what you
type, as in the [Script](plugin-script.md) editor. A new step starts with a script that returns its
body as it is.

Each run starts from a fresh Lua state in a sandbox of its own: no
`io`, `os`, `require`, `load`, `dofile`, `collectgarbage`, `print`,
`string.dump`, `debug` or `coroutine`; no network and no file system. A
global a script sets is gone on the next request.

## What it returns

- A string replaces the target: the body (the whole body of its side
  by default, or where its **To** rows say), a header or a query
  parameter. For JSON, return `json.encode(value)`.
- A second value sets the body's `Content-Type`:
  `return body, "text/csv"`. Without one, a body built by `json.encode`
  is sent as `application/json` unless the message was JSON already.
- A variable target takes any JSON value: a table, a string, a number.
- Nothing (`return`, or `return nil`) leaves the target as it was; the
  step shows as skipped.

Any other value for a body, header or query parameter fails the step
with `invalid_result` (`script must return a string (use
json.encode(...) for JSON) or nil; got a table`), and so does a value
JSON cannot hold (a function) for a variable. Returning the body
unchanged writes nothing, byte for byte, even when the body is not
valid UTF-8.

## What a script reads

The same globals as a Script step:

| Global | What it holds |
|--------|---------------|
| `req` | The request: `req.headers` (names in lower case), `req.query`, `req.body`, `req.content_type`, and the facts a template reads: `req.path`, `req.method`, `req.request_id`, `req.timestamp`, `req.client_ip`, `req.client_cert`, `req.caller`, `req.path_params`, `req.allowed_methods`. On a response step, the request as it was forwarded, without its body |
| `res` | On a response step, the response: `res.headers`, `res.status`, `res.body`, `res.content_type`. `nil` on a request step |
| `vars`, `context`, `steps`, `input` | As in [Script](plugin-script.md#what-a-script-reads); `steps` is read only at every level: a write stops the script |
| `err` | In a catch or On error, the error being handled (`err.type`, `err.message`, `err.status`) |
| `outputs` | An empty table: each name the script sets (`outputs.order_id = 42`) is a named value its **To** rows write |

A body is a string of the bytes the proxy holds. It is read when the
script first reads `req.body` or `res.body`, not before.

## The body

At the top of the configuration, **Full body** or **Head only**:

- **Full body** (the default): the step holds its side's body, up to
  the tenant's limit, and the script reads it.
- **Head only**: the step runs on the head, before the body arrives,
  and holds none; `req.body` (or `res.body`) is `nil`. Use it for a
  script that reads headers or variables and sets a header or a
  variable. A Head only step whose target is the whole body still
  replaces it, without having read it.

Lua 5.4 does not stream: a script that only maps the records of a
large array still holds the whole body. Use Script's Stream mode for
that.

## Memory limit

Each run may use a bounded amount of memory, set under **Memory limit**:

- **Flat**: a fixed size, 4 MiB by default, enough for a script that
  decodes and encodes a JSON body up to about 250 KB.
- **Body ×**: a multiple of the body the step holds, for a step whose
  bodies vary widely in size. It starts at 12 ×, about what a script
  that decodes a JSON body and encodes it again needs.

Body × gives at least 8 MiB. Either way the limit is at most what the
node allows per call (128 MiB unless the operator changed it); the
editor says which. A run that needs more fails with `memory_limit`,
naming the setting, even when the script catches the error it gets; on
a Flat limit the message suggests Body × for bodies that vary. The
step's summary shows the memory a run used of its limit (`2 of 4 MiB`).

A run also stops at the step's time limit (the **Timeout** in the
step's Policy), failing with `timeout`; an endless loop ends there.
Recursion that goes too deep fails with `stack overflow` at the line of
the recursive call (`line 12: stack overflow`), or with `memory_limit`
when the limit is reached first.

## JSON

`json.decode`, `json.encode`, `json.null` and the helpers `obj`, `arr`,
`blank`, `omit_blank`, `map` and `merge` work as in
[Script](plugin-script.md#json-in-a-script): an object keeps its key
order through `json.decode` and `json.encode`, `obj` builds one in the
order of its arguments, and an empty `json.decode`d array stays an
array. `json.decode` builds every table at once; its `lazy` option is
accepted and changes nothing.

`pairs` walks a table's keys in a fixed order, the one Script uses:
integer keys first in ascending order, then the rest sorted, so a
decoded object's keys come out sorted, not in their order in the text;
`json.encode` keeps that order.

## Functions

| Function | What it does |
|----------|--------------|
| `store.get(store, key, fallback)` | The value, or `fallback` (`nil` without one) when missing |
| `store.put(store, key, value, opts)` | `true`; `false, "store_key_exists"` when `obj("if_absent", true)` found the key there. `ttl` in seconds |
| `store.update(store, key, opts)` | The new value; `false` and a reason when the key is missing and `create_if_missing` is not set. `opts` as the Store step's (`mode`, `by`, `value`, `initial`) |
| `store.delete(store, key)` | Whether a key was deleted |
| `store.list(store, opts)` | `entries, more`: `entries` an array of `{key, value, age}`, `more` true when more matched than `limit` took; `prefix` |
| `tenant.var("NAME")`, `tenant.secret("NAME")` | As in [Script](plugin-script.md#what-a-script-reads): a plain variable's value, a secret's reference |
| `pipeline.call("name", inputs)` | Runs another pipeline of the tenant and returns its result; `req`, `res` and `vars` are then what it left, its body included |
| `fail(type, message, status)` | Ends the script and fails the step with that error, as a [Fail](plugin-fail.md) step does |
| `log(...)` | Writes its arguments, as text and separated by spaces, to the proxy's log, at most 50 lines a run |
| `now()`, `now("ms")`, `now("unix")` | The time now: ISO 8601 text in UTC to the second, or Unix milliseconds or seconds as integers |
| `time.add(t, seconds)` | `t` moved by `seconds`: ISO 8601 text gives ISO text back (in UTC, keeping milliseconds when there are any), a Unix number a number |
| `uuid()` | A random UUID (version 4) |
| `random.int(min, max)`, `random.pick(list)`, `random.string(n, alphabet)` | A random integer in `min..max`, a random element of a non-empty array, and `n` random characters (at most 10,000; letters and digits unless `alphabet` is given) |

The store functions have the [Store step's](caching-and-store.md)
semantics. A script that reads from a secret store is recorded as
Script's are: see [Secret stores](caching-and-store.md#secret-stores).

The rest is the language's own: `string` (with Lua patterns and
`string.format`), `table`, `math` (`math.random` included) and `utf8`.

Not here yet:

- `os.date`, `os.time`, `os.clock` and `os.difftime`;
- `random.seed`;
- `xml`;
- the options of `json.encode` (`omit_nulls`, `omit_empty`).

## Errors

An error the script does not catch fails the step with `script_error`
and its line: `line 3: attempt to call a nil value (global 'nofn')`.
An error raised with a table instead of text has no message of its own
(`(error object is a table value)`).

`fail` and a failure of the store or of a called pipeline fail the step
with their type (`store_full`, `store_invalid_value`, a called
pipeline's). A script handles one with `pcall` and reads its type as
`e.type`:

```lua
local ok, n = pcall(store.update, "counters", "hits",
  obj("mode", "increment", "create_if_missing", true))
if not ok then
  if n.type == "store_full" then return "0" end
  error(n, 0)
end
return tostring(n)
```
