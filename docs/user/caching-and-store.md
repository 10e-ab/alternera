---
title: The pipeline store and cache
section: Traffic control
order: 11
summary: Named key-value stores a tenant's pipelines and scripts share, kept in memory on each proxy instance, for counters, flags, lookups and values one request leaves for the next; and the cache container, which runs its steps once and replays what they did.
verified: "0.1.0"
---

A pipeline step sees one exchange. The store is where a pipeline keeps a
value for later requests: a counter, a "seen this before" marker, a
token another pipeline fetched, a lookup table built once. It is a set
of named key-value stores that belong to the tenant: every pipeline and
every script of the tenant reads and writes the same stores.

## Stores

A store is a name, 1 to 64 of the characters `A-Z a-z 0-9 _ . -`. It
needs no setting up: the first write to a name creates it, with the
tenant's defaults (see [Store and cache](tenant-settings.md#store-and-cache)).
To give a store its own settings before anything writes to it, create it
with **New store** on the [Stores tab](#the-stores-tab).
Keys are text; a key over 1024 bytes is stored under its SHA-256, so
keys built from long URLs never fail. Keys that start with `$cache/`
hold [cache containers'](#cache-containers) entries: a Store step or a
script can read, list and delete them, and a put or an update of one
fails with `store_invalid_value`. Values are plain data: text,
numbers, true and false, null, lists and objects.

Every entry has a lifetime. Without one it gets the store's default
(300 seconds unless the tenant or the store says otherwise); a lifetime
of 0 never expires. An entry is gone from the moment its lifetime ends.

Entries live in memory on the proxy instance that wrote them. See
[Several proxy instances](#several-proxy-instances) for what that means
when more than one instance serves the tenant, and note that a restart
empties every store.

## The Store step

A **Store** step does one operation on one key of one store. **Key**,
and a text **Value** or **Default**, are templates: `${path}`,
`${var.customer_id}`, `${steps.lookup.value}`. A JSON value (an object,
a list, a number) is written as it is, and **From** writes what a place
of the exchange holds, a variable or a step's output, keeping its shape.

| Operation | What it does | Outputs | Fails with |
|---|---|---|---|
| get | Reads the key. A missing key gives **Default** when there is one; the default is not written back. | `value`, `found`, `age` | `store_key_not_found` (missing, no default) |
| put | Writes the key, with an optional **TTL**. With **Only if absent** an existing key is left alone. | `written` | `store_key_exists` (only if absent) |
| update | Changes the key atomically: **replace** (an existing key only), **increment** (add **By** to a number) or **merge** (an object's fields into a stored object). Increment and merge can **Create if missing** from an **Initial** value. Without a TTL the key keeps its expiry. | `value`, `created` | `store_key_not_found`, `store_type_mismatch` |
| delete | Removes the key. A missing key is not an error. | `deleted` | — |
| list | Returns the store's entries, roughly oldest written first (an entry read while its store was full can have moved to the end), as a list of `key`, `value` and `age`: those whose key starts with **Key prefix** (a template) when one is given, at most **Limit** (default 100, up to 1000). It takes no key. | `value`, `count`, `truncated` | — |
| invalidate | Removes the entry a [cache container](#cache-containers) of the same pipeline would use. It takes no store or key: it names the **Cache** and gives **Inputs**, see [Invalidating an entry](#invalidating-an-entry). | `deleted`, `key` | — |

The outputs go where the step's To list says; `value` is the default
output, so a single target row writes it. Any step can fail with
`store_value_too_large` (over the store's limits) or
`store_invalid_value` (a bad name or key, a put or update of a key that
starts with `$cache/`, or a value that is not plain data). Every one of
these error types can be caught by name in a **try**, for example to
fall back when a cached token is missing.

"Atomically" means that ten requests incrementing the same counter at
the same moment leave it ten higher, and that of many puts with **Only
if absent** exactly one succeeds: a simple lock.

A lock entry is an entry like any other: when the store or the tenant is
full, [eviction](#limits-and-eviction) can remove it before its lifetime
ends, and the next put with **Only if absent** then succeeds while the
first holder still believes it has the lock. Keep locks in a store of
their own whose limits leave room for every lock you take, and give each
lock a lifetime, so a holder that never deletes it does not keep it
forever.

In a preview, a dry run or a match test, put, update and delete do not
write. They return what the write would have returned, and the step's
record says `skipped: dry_run`. A get reads the store for real.

## Cache containers

A **cache** container holds steps, like a try. The first time it runs
for a key (a miss) its steps run, and the proxy keeps what they did. The
next time (a hit) it does the same again without running them: a
Request step's call is not made, a slow script is not run. Use it around
a lookup that gives the same answer for a while: an exchange rate, a
customer's plan, a token.

What a hit does again is what the steps changed, as changes:

* the headers they set, added or removed, by name. A header the steps
  did not touch stays as this request sent it, so a hit never carries
  one client's `Authorization` or cookies into another's request;
* the variables they set or removed;
* their outputs (`${steps.<id>.<output>}`) for the steps after the
  container;
* a body they changed, and its content type;
* an answer: a **Respond** inside is answered again with the same
  status, headers and body; a **Return** inside ends the side again.

A failure inside is never kept: it goes on to a try around the
container, or to On error, as it would without the cache, and the next
request runs the steps again.

### Settings

| Setting | What it does |
|---|---|
| Key | A template naming what makes two requests the same. Default `${method} ${scheme} ${host} ${port} ${path}?${query}`, for example `GET https api.example.com 443 /rates?`: the whole origin is in it, so a pipeline that matches several hosts, ports or schemes never gives one what its steps did for another. |
| TTL | How long an entry is kept, in seconds; 0 keeps it until it is evicted. Default: the store's lifetime. |
| Store | Empty: the entries are the container's own. A store name: they live in that tenant-wide store, where its limits apply, under `$cache/<container id>/<key>`. A container with the same id in another pipeline shares them; a container with another id, a Store step and a script never read or overwrite them. |
| Skip lookup when | Conditions. When they hold, the steps run as on a miss and the entry is written again: a way to refresh it, for example on `Cache-Control: no-cache`. |
| Store when | Conditions checked after the steps. When they do not hold, nothing is kept. |
| Wait | How long a request that misses waits for another request already filling the same entry, in milliseconds (0 to 60000; default from the tenant settings, 5000). |
| Limits | The largest number of entries, value and memory for the container's own entries. A response cache also takes `max_body_bytes` and `spill_threshold_bytes` (in the pipeline's JSON). |

The key can use `${method}`, `${path}`, `${query}`, `${host}` (without
the port), `${port}` (80 or 443 when the request names none), `${scheme}`
(`http` or `https`), `${client_ip}`, `${header.<name>}`, `${var.<name>}`,
`${steps.<id>.<output>}`, `${input.<name>}`, `${path.<name>}` and
`${body}`. A part that does not resolve (a variable no step set, a
header the request did not send) does not become an empty string: the
container is bypassed for that request, its steps run and nothing is
kept. The save warns when the key reads a variable no step before the
container writes. A key that reads `${body}` makes the container wait
for the request body, like a choice after a body step.

Two requests that differ never share a key. In a value, every character
the key's own text holds, and `%`, is written as `%XX`: with the key
`${header.a}:${header.b}`, the values `x:y` and `z` make `x%3Ay:z`,
while `x` and `y:z` make `x:y%3Az`. The parts of a key need text between
them, so `${header.a}${header.b}` is refused on save. A key whose values
hold none of those characters, like the default's
`GET https api.example.com 443 /rates?`, reads
as it is in the record, and in the Stores tab after
`$cache/<container id>/` when the container uses a named store.

Leave out of the key nothing that changes the answer. A cache whose key
is only `${path}` around a Request step that sends the caller's token
gives every caller the first caller's answer.

### Outputs

A step after the container reads `${steps.<cache id>.status}`: `hit`,
`miss` or `bypass`. `key` is the key it used, `age` the entry's age in
seconds on a hit, and `reason` why it was bypassed: `key_unresolved`,
`skip_lookup`, `store_when_false`, `error`, `body_unheld` (its steps
read a body the proxy could not hold), `too_large`, `wait_timeout`,
`aborted` (the request it waited for gave up) or `dry_run`.

### Many requests at once

When requests for the same key arrive together, the first fills the
entry and the others wait for it, at most **Wait** and never past the
pipeline's deadline. They then replay its entry. A request that waits
too long, or whose filler fails, runs the steps itself and keeps
nothing.

### Its own entries and saving the pipeline

Without a **Store** the container's entries belong to the pipeline's
steps as they are: a save that changes the pipeline's steps starts the
container empty, and the old entries are removed shortly after. Entries
in a named store stay when the pipeline is saved. They are found by the
container's id: two pipelines that share a cache give its container the
same id and the same **Store**, and renaming the id starts it empty.

A preview, a dry run and the match tester look entries up but never
write one; the container's record says the write was skipped.

### Examples

A rate looked up once a minute, answered from the cache:

```json
{"type": "cache", "id": "rate", "key": "${query}", "ttl": 60,
 "steps": [
   {"id": "fetch", "plugin": "request", "settings": {
     "url": "https://rates.example.com/latest?${query}",
     "proxy_user_id": "<proxy user id>",
     "targets": [{"output": "body", "to": {"in": "vars", "name": "rate"}}]}}
 ]}
```

A whole answer kept per customer, with a Respond inside:

```json
{"type": "cache", "id": "profile", "key": "${header.X-Customer}", "ttl": 300,
 "steps": [
   {"id": "lookup", "plugin": "request", "settings": {"url": "https://crm.example.com/c/${var.customer}",
     "proxy_user_id": "<proxy user id>"}},
   {"id": "answer", "plugin": "respond", "settings": {"status": 200, "body": "${steps.lookup.body}"}}
 ]}
```

### The response cache

A cache whose only step is **Upstream**, standing alone in
Implementation (or alone in a try there), caches the upstream's
response. Continue cannot be cached.

In the pipeline editor, make one from the **Upstream** card: **Cache its
response** puts a new cache container around the Upstream step where it
stands (inside the try, when it is alone in one), with every setting at
its default, and the cache's card then shows its **Response rules**.
**Remove the cache** on that card takes the cache away and leaves the
Upstream step as it was. Both are changes to the draft like any other:
they show under **Changes in this draft**, and **Discard draft** undoes
them.

* A **GET** or **HEAD** whose key holds a stored response is answered
  from it: the status, the headers and the body the upstream sent, with
  an `Age` header saying how old it is. The upstream is not called, and
  the recorded exchange says it was answered from the cache.
* Before and After run on every request, hit or miss. The stored
  response is the upstream's as it came, before After changed it; After
  shapes it again for each request.
* On a miss the upstream's response is kept when all of these hold
  (the first three can be changed on the container):
  * its status is one of 200, 203, 204, 301, 404 and 410;
  * it has no `Set-Cookie` header (with **Allow Set-Cookie** on, the
    stored cookie goes to every request with the same key: turn it on
    only for a cookie that is the same for everyone, or put what tells
    clients apart in the key);
  * the request had no `Authorization` header;
  * it is not a 206 Partial Content or an event stream;
  * its body ends within the cache's body limit (default 50 MB).
* Without a key of its own, the response cache keys on the default,
  `${method} ${scheme} ${host} ${port} ${path}?${query}`: a pipeline that
  matches several hosts, ports or schemes never answers one with
  another's response. A key you set is used as it is.
* The request's `Accept-Encoding` is part of the key, so a compressed
  body never reaches a client that did not ask for it. The default key
  holds the method, so a HEAD is never answered from a GET's entry. A
  HEAD never stores an entry (its response has no body); under a key
  without the method it is answered from the GET's.
* **Add X-Cache-Status** says on the response what the cache did:
  `x-cache-status: hit` (answered from an entry), `miss` (looked up, not
  found, and kept), or `bypass` (the upstream was called but nothing was
  looked up or kept: a request with `Authorization`, a key that does not
  resolve, a refresh by **Skip lookup when**, or a response the rules
  above refuse, such as a 500 or one with `Set-Cookie`). A method the
  cache never keeps, such as a POST, gets no header. The name is written
  in lower case, as every header a pipeline adds is.
* The cache keeps entries for its own lifetime and never serves an
  expired entry.

**The key alone decides who shares an entry.** The response cache does
not read `Cache-Control`, `Vary` or `Expires`. A response marked
`Cache-Control: private` or `no-store`, or one that varies by a header
the key leaves out (`Vary: Cookie`, `Vary: Accept-Language`), is still
kept and served to every request with the same key. Put such a header in
the key (`${header.Accept-Language}`), keep responses that must not be
shared out of the cache, or exclude them with a **Store when** condition
on the response (`response_header` `cache-control` contains `private`).

Whatever the response cache does not keep reaches the client unchanged.

**Large and streamed bodies.** Turning the cache on does not make the
proxy hold a response: the body goes to the client piece by piece as it
arrives, as it would without the cache, and the cache keeps a copy
beside it. A copy larger than the spill threshold (the container's
`limits.spill_threshold_bytes`, else the tenant's **Spill to file
above** on the
[**Configuration**](app:/tenants/{tenant}?tenants_tab=settings) tab,
256 KiB) is kept in a file under the tenant's storage directory instead
of in memory; files, like entries, last only until the proxy restarts.
The copy is kept only when the body ended cleanly within the body limit:
the tenant's **Largest cached body** (50 MiB), or the container's
`limits.max_body_bytes` when that is smaller. A body that passes the limit still reaches the
client whole, and its copy is dropped at once. When the client goes
away, the upstream breaks off or a body step fails, nothing is kept;
the cache's statistics count a bypass.

A hit sends the stored body as a stream, at the pace the client reads
it, followed by the trailers the upstream sent after it. The stored
copy is always the upstream's body: body steps in After run on every
hit as on the miss, on the same terms (a body larger than the tenant's
body inspection limit goes through steps that stream; steps that need
the whole body run without it). On a hit those streaming steps run
over the whole stored body before the first byte goes out.

Requests that miss while the first one is still fetching wait for its
entry, whole, up to the container's **Wait**; they do not join its
stream. Two requests on the same HTTP/2 connection do not wait on each
other: the second goes to the upstream itself.

### Invalidating an entry

A Store step with the operation **invalidate** removes the entry a cache
container of the same pipeline would use. **Cache** is the container's
id. **Inputs** give the parts of its key that this request does not
have, by the key's own names: for a container with the default key, a
`PUT /customers/7` can drop the cached `GET` of the same origin with

```json
{"plugin": "store", "settings": {"operation": "invalidate", "cache": "customer",
  "inputs": {"method": "GET", "query": ""}}}
```

Parts not given come from the request as it is. The step's `deleted`
output says whether an entry was there, `key` which key it used. In a
dry run nothing is removed.

A response cache keeps one entry per `Accept-Encoding` under the same
key. Invalidating it removes all of them, so a client that asks for gzip
and one that asks for nothing both reach the upstream again.

## Lua store functions

A Script step has the same operations in Lua, in Lua's own style:

```lua
local token = store.get("tokens", "partner")             -- nil when missing
local mode = store.get("config", "mode", "strict")         -- a default when missing

store.put("seen", req.path, {at = os.time()}, {ttl = 60})
local ok, err = store.put("locks", "job-1", true, {if_absent = true})
-- ok is false and err "store_key_exists" when the key is there

local n = store.update("counters", "hits", {mode = "increment", by = 1, create_if_missing = true})
local profile = store.update("profiles", id, {mode = "merge", value = {plan = "pro"}})
local deleted = store.delete("seen", req.path)             -- true or false

local users, more = store.list("profiles", {prefix = "user:", limit = 50})
for _, entry in ipairs(users) do
  -- entry.key, entry.value, entry.age (seconds since written)
end
-- more is true when more entries matched than the limit took
```

A miss is `nil` and a failed condition returns `false` and the error's
name, so the script can handle them inline. A failure the script cannot
handle (a value over the limits, a bad name, a type mismatch) stops the
script, and the step fails with the store's error type, which a try
catches by name. Each call counts towards the script's time limit, and a
value read that is larger than the script may hold fails with
`store_value_too_large`. In a dry run the writes return what they would
have returned and write nothing.

## Limits and eviction

Each store has a lifetime for new entries, a maximum number of entries,
a largest value and a memory budget. The tenant's settings give the
defaults and two caps no store can exceed: the tenant's total memory and
total entries ([Store and cache](tenant-settings.md#store-and-cache)). A
store's own values are set on the
[**Stores**](app:/pipelines?pipelines_tab=stores) tab of the Pipelines
page.

When a write would take a store or the tenant over a limit, the proxy
first removes the entries read least recently, then writes. The Stores
tab counts each removal as an eviction. A single value larger than the whole
budget is refused with `store_value_too_large`.

## Secret stores

A store marked **Secret** on the
[**Stores**](app:/pipelines?pipelines_tab=stores) tab keeps its values
out of every record. A Store step that reads from it still hands
the value to the steps after it, but the pipeline execution records the
variables it wrote, and its `value` output, as `[secret store value]`,
whatever the tenant's redaction rules. The Stores tab and the MCP tools
show only that a key exists and its size.

A value a Script step reads from a secret store with `store.get` is not
marked: a script that keeps a secret should write it to a variable whose
name the tenant's header redaction covers.

## The Stores tab

The [**Stores**](app:/pipelines?pipelines_tab=stores) tab of the
Pipelines page lists the tenant's stores on the instance that serves the
page: entries, memory, evictions, hits and misses per store, and the
tenant's totals. Cache containers with entries of their own are listed
apart, by the pipeline's name (a link to its editor; the full id shows
when you hover it), the pipeline's version and the container's id, with
their bypasses and the bytes their bodies take on disk. A pipeline
deleted since shows the name it last had with "(deleted)", and one whose
name is not known shows its id. These containers are shown,
not opened or cleared (a save that changes the pipeline's steps empties
them). For a named store an admin can look
up a key, delete one, clear the store, and set its lifetime, limits,
description and **Secret** flag. **New store** creates a store by name,
with any of those settings (blank ones keep the tenant's defaults); it
opens empty, and a name that already exists is refused rather than
overwritten. The settings are kept in the database and shared by every
instance; the entries are not.

The MCP tools `list_stores`, `list_store_keys`, `get_store_entry`,
`delete_store_entry`, `clear_store` and `update_store_config` do the same
for an assistant or a script ([MCP](mcp.md)).

## Several proxy instances

When several proxy instances share one database behind a load balancer,
each keeps its own entries. The same key can hold different values on
two instances, a delete reaches only the instance that ran it, and a
counter counts per instance. Use the store for what may be per instance:
caches, rate-style counters, markers that only need to hold most of the
time. Keep what must be the same everywhere in a variable or in a system
the pipeline calls.

A cache container behaves the same way: each instance fills its own
entries, and requests wait only for a fill on their own instance.

## Complete examples

Each example gives a pipeline's sections in their stored form, as the
MCP tools, the JSON:API and an import take them (see
[Pipelines and steps](pipelines.md#pipelines-and-steps)); the host
pattern and the conditions are left out. A Request step's
`proxy_user_id` names the proxy user its call is made as (see
[The Request plugin](pipelines.md#the-request-plugin)).

### A counter

Counts the requests each client sends in an hour and tells the upstream
the count in a header. Ten requests at once leave the counter ten higher.

```json
{"before": [
   {"id": "count", "plugin": "store", "settings": {
     "operation": "update", "store": "counters", "key": "hits:${client_ip}",
     "mode": "increment", "by": 1, "create_if_missing": true, "initial": 0, "ttl": 3600,
     "targets": [{"output": "value", "to": {"in": "vars", "name": "hits"}}]}},
   {"id": "tell", "plugin": "rewrite", "settings": {"rewrites": [
     {"type": "headers", "set": {"X-Request-Count": "${var.hits}"}}]}}],
 "implementation": [{"id": "continue", "plugin": "continue"}],
 "after": [],
 "on_error": []}
```

The TTL is set when the key is created; later increments keep its
expiry, so the count starts again an hour after the client's first
request. The [**Stores**](app:/pipelines?pipelines_tab=stores) tab shows
one key per client in `counters`.

### A token store

Fetches a partner's token once, keeps it in the store `tokens` for 50
minutes and sends it with every request. A request that finds no token
fetches one; the others read it. Mark `tokens` as **Secret** on the
Stores tab so the token stays out of the records.

```json
{"before": [
   {"type": "try", "id": "token",
    "steps": [
      {"id": "read", "plugin": "store", "settings": {
        "operation": "get", "store": "tokens", "key": "partner",
        "targets": [{"output": "value", "to": {"in": "vars", "name": "token"}}]}}],
    "catches": [{"errors": ["store_key_not_found"], "then": "continue",
      "steps": [
        {"id": "login", "plugin": "request", "settings": {
          "method": "POST", "url": "https://auth.partner.example/oauth/token",
          "proxy_user_id": "<proxy user id>",
          "targets": [{"output": "body", "to": {"in": "vars", "name": "login"}}]}},
        {"id": "keep", "plugin": "store", "settings": {
          "operation": "put", "store": "tokens", "key": "partner", "ttl": 3000,
          "from": {"in": "vars", "name": "login", "path": "access_token"}}},
        {"id": "use", "plugin": "store", "settings": {
          "operation": "get", "store": "tokens", "key": "partner",
          "targets": [{"output": "value", "to": {"in": "vars", "name": "token"}}]}}]}]},
   {"id": "auth", "plugin": "rewrite", "settings": {"rewrites": [
     {"type": "headers", "set": {"Authorization": "Bearer ${var.token}"}}]}}],
 "implementation": [{"id": "continue", "plugin": "continue"}],
 "after": [],
 "on_error": []}
```

Requests that arrive together while the token is missing each fetch
one. To fetch it once, put the Request step in a
[cache container](#cache-containers) with the store `tokens` and a
fixed key instead: the others wait for the first.

### Invalidate on PUT

Answers `GET /customers/<id>` from a lookup kept for five minutes, and
drops that entry when the same customer is changed with a `PUT`, so the
next GET looks the customer up again.

```json
{"before": [
   {"type": "choice", "id": "by-method",
    "branches": [
      {"when": [{"type": "method", "operator": "equals", "value": "GET"}],
       "steps": [
         {"type": "cache", "id": "customer", "key": "${path}", "ttl": 300,
          "steps": [
            {"id": "lookup", "plugin": "request", "settings": {
              "method": "GET", "url": "https://crm.example.com/api${path}",
              "proxy_user_id": "<proxy user id>"}},
            {"id": "answer", "plugin": "respond", "settings": {
              "status": 200, "content_type": "application/json",
              "body": "${steps.lookup.body}"}}]}]},
      {"when": [{"type": "method", "operator": "equals", "value": "PUT"}],
       "steps": [
         {"id": "forget", "plugin": "store", "settings": {
           "operation": "invalidate", "cache": "customer"}}]}]}],
 "implementation": [{"id": "continue", "plugin": "continue"}],
 "after": [],
 "on_error": []}
```

The key is only `${path}`, so the GET and the PUT of one customer
resolve the same key and the invalidate needs no **Inputs**. A key that
holds `${method}` would take `"inputs": {"method": "GET"}`. The PUT goes
on to the upstream.

### A response cache with After

Keeps the upstream's answers to `GET` for a minute and shapes each
response in After, hit or miss: the internal `Server` header goes, a
`Cache-Control` for the client is set, and the JSON field `internal` is
removed from the body.

```json
{"before": [],
 "implementation": [
   {"type": "cache", "id": "responses", "ttl": 60, "response": {"status_header": true},
    "steps": [{"id": "upstream", "plugin": "upstream"}]}],
 "after": [
   {"id": "headers", "plugin": "rewrite", "settings": {"rewrites": [
     {"type": "headers", "remove": ["Server"], "set": {"Cache-Control": "public, max-age=60"}}]}},
   {"id": "strip", "plugin": "transform", "settings": {"actions": [
     {"action": "json_remove", "field": "internal"}]}}],
 "on_error": []}
```

The stored copy is the upstream's response as it came, `Server` header
and `internal` field included; After removes them again on every hit.
The first response carries `x-cache-status: miss`, the next ones `hit`
and an `Age`, and their recorded exchanges say the upstream was not
called.
