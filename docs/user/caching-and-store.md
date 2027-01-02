---
title: The pipeline store and cache
section: Traffic control
order: 11
summary: Named key-value stores a tenant's pipelines and scripts share, kept in memory on each proxy instance or in the database, for counters, flags, lookups and values one request leaves for the next; and the cache container, which runs its steps once and replays what they did.
verified: "0.9.0"
---

A pipeline step sees one exchange. The store is where a pipeline keeps a
value for later requests: a counter, a "seen this before" marker, a
token another pipeline fetched, a lookup table built once. The cache
container builds on it to run a slow lookup, or the upstream call
itself, once and replay the result. This page explains both, their
limits, and how to watch them on the Stores tab.

## Stores

A store is one of the tenant's named key-value stores; every pipeline
and every script of the tenant reads and writes the same stores. A name
is 1 to 64 of the characters `A-Z a-z 0-9 _ . -`. A store needs no
setting up: the first write to a name creates it with the tenant's
defaults ([Store and cache](tenant-settings.md#store-and-cache)). To give
a store its own settings before anything writes to it, create it with
**New store** on the [Stores tab](#the-stores-tab).

Keys are text; a key over 1024 bytes is stored under its SHA-256, so
keys built from long URLs never fail. Keys that start with `$cache/`
hold [cache containers'](#cache-containers) entries: a Store step or a
script can read, list and delete them, but a put or an update of one
fails with `store_invalid_value`. Values are plain data: text, numbers,
true and false, null, lists and objects.

Every entry has a lifetime. Without one it gets the store's default
(300 seconds unless the tenant or the store says otherwise); a lifetime
of 0 never expires. An entry is gone the moment its lifetime ends.
A local store, the default kind, keeps its entries in memory on the
proxy instance that wrote them, and a restart empties it; see
[several proxy instances](#several-proxy-instances),
[synchronized stores](#synchronized-stores) for one value per key across
them, and [persistent stores](#persistent-stores) for entries kept in
the database through restarts.

Pipelines reach a store with the [Store](plugin-store.md) step, whose
page lists the operations (get, put, update, delete, list, invalidate),
their outputs and errors. Scripts use the
[Lua store functions](#lua-store-functions).

## Stores in environments [pro]

Each [environment](variables-and-auth-profiles.md#environments) has stores
of its own. A request that runs in an environment reads and writes that
environment's entries: a Store step, a script's store functions, a cache
container and a response cache all use them, so a counter, a token or a
cached response kept in QA is never seen in Prod, nor by requests in no
environment, which keep the tenant's own. The stores share their names
and settings (lifetime, limits, **Secret**, **Kind**): a store set up once
is set up in every environment. Each environment's entries count against
those limits on their own, so a store limited to 1,000 entries holds up
to 1,000 in each. [Throttles](plugin-throttle.md) and
[circuit breakers](plugin-circuit_breaker.md) keep their state per
environment too.

The [Stores tab](#the-stores-tab) shows the entries of the environment
the sidebar's environment picker names, and the MCP store tools take an
`environment_id`. A [trigger's](pipeline-triggers.md#where-a-trigger-runs)
run uses the stores of the environment it runs in (the tenant's own in
Live), and a pipeline test its private one. Deleting an
environment deletes its entries, persistent ones included. Without the
environments licence a request runs in Live or in the built-in
[Saved](variables-and-auth-profiles.md#saved-and-live) environment, which
keeps its stores; the other environments' entries stay where they are
until the environment is deleted.

## Lua store functions

A Script step has the same operations in Lua's own style:

```lua
local token = store.get("tokens", "partner")             -- nil when missing
local mode = store.get("config", "mode", "strict")         -- a default when missing

store.put("seen", req.path, {at = now("unix")}, {ttl = 60})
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
catches by name. Each call counts towards the script's time limit, and
reading a value larger than the script may hold fails with
`store_value_too_large`. In a dry run the writes return what they would
have returned and write nothing.

## Limits and eviction

Each store has a lifetime for new entries, a maximum number of entries,
a largest value and a memory budget. The tenant's settings give the
defaults and two caps no store can exceed, the tenant's total memory and
total entries ([Store and cache](tenant-settings.md#store-and-cache)). A
store's own values are set on the
[**Stores**](app:/pipelines?pipelines_tab=stores) tab of the Pipelines
page.

When a write would take a store or the tenant over a limit, the proxy
first removes the entries read least recently, then writes; the Stores
tab counts each removal as an eviction. A single value larger than the
whole budget is refused with `store_value_too_large`.

## Secret stores

A store marked **Secret** on the
[**Stores**](app:/pipelines?pipelines_tab=stores) tab keeps its values
out of every record. A Store step that reads from it still hands the
value to the steps after it, but the pipeline execution records the
variables it wrote, and its `value` output, as `[secret store value]`,
whatever the tenant's redaction rules. The Stores tab and the MCP tools
show only that a key exists and its size.

The same goes for a Store step's update, and for a To row to a context
name or an Outer pipeline parameter.

A Script step that reads from a secret store (`store.get`, `store.list`
or `store.update`) is recorded the same way. Since the script may have
put the value anywhere, every variable, context name and Outer pipeline
parameter it wrote, and its returned value and named `outputs`, are
recorded as `[secret store value]`. So is a record script's returned
body.

If the script then fails, its error keeps its type, status and line
number, and the rest is held back:

- A Lua error's text is withheld.
- The message of `fail()` has every text it read from a secret store
  replaced by `[secret store value]`. The replacement finds a value only
  as it was read: a number, a text under 4 characters or one the script
  changed first (cut, encoded) stays in the message, so a `fail()`
  message should not quote what it read.
- A `fail()` error type that holds a text it read becomes `failed`.
- A script that read more than 1,000 texts from secret stores has the
  whole message withheld, and its `fail()` type becomes `failed`.
- When a record script's `each`, `head` or `tail` returns something JSON
  cannot hold, such as text that is not UTF-8, after such a read, the
  error names the byte but quotes none of the text.
- When the script calls a pipeline with `pipeline.call` and that
  pipeline fails, the failure, which becomes the step's, is replaced the
  same way as a `fail()` message.

What is not withheld:

- A header or body either step writes is part of the exchange and
  follows the tenant's redaction rules for it.
- A later step that copies the value somewhere else records the copy as
  it is, and so does a pipeline the script passed the value to as an
  input.
- A value saved again in a store that is not marked **Secret**, with
  `store.put` or a Store step, is an ordinary value there: the Stores tab
  shows it, and a later read of it is recorded as it is.

> **A secret store hides values from view, not from the people who write
> pipelines.** A step that reads the store holds the real value, and its
> author can save it in an ordinary store or send it to a server of their
> own. Mark every store **Secret** that a pipeline copies such a value to,
> and give the Developer role only to
> [people you trust with them](members-and-clients.md#what-a-developer-does-not-see).

## The Stores tab

The [**Stores**](app:/pipelines?pipelines_tab=stores) tab of the
Pipelines page lists the tenant's stores on the instance that serves the
page: entries, memory, evictions, hits and misses per store, and the
tenant's totals. It shows the entries of the environment the header's
picker names, and says which: the built-in
[Saved](variables-and-auth-profiles.md#saved-and-live) environment keeps
entries apart from Live's, as every
[environment](#stores-in-environments) does where licensing covers
them. The settings are the same in every environment.

Opening a named store lists its keys and looks a key up (a secret
store's value is never shown); **Find in value** marks every match in
the value looked up. A tenant admin or a developer can also delete a
key, clear the store, and set its lifetime, limits, description and
**Kind** ([synchronized](#synchronized-stores) or
[persistent](#persistent-stores) stores). The **Secret** flag is a
tenant admin's alone: a developer sees it ticked or not and cannot
change it, mark a new store secret, or delete the settings of a store
that is. **New store** creates a store by name with any of those
settings (a blank one keeps the tenant's default), its Kind included, so
a store meant to be synchronized or persistent starts as one instead of
being changed later, which starts it empty; it opens empty, and a name
that already exists is refused rather than overwritten. The
settings are kept in the database and shared by every instance; the
entries are not, except a persistent store's.

Cache containers with entries of their own are listed apart, by the
pipeline's name (a link to its editor; hover for the full id), the
pipeline's version and the container's id, with their bypasses and the
bytes their bodies take on disk. A pipeline deleted since shows its last
name with "(deleted)", and one whose name is not known shows its id.
These containers are shown, not opened or cleared; a save that changes
the pipeline's steps empties them.

The MCP tools `list_stores`, `list_store_keys`, `get_store_entry`,
`delete_store_entry`, `clear_store` and `update_store_config` do the
same for an assistant or a script ([MCP](mcp.md)); all but the last take
an `environment_id` for an environment's entries.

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

When a count or a "seen this before" marker must hold across instances,
make the store [synchronized](#synchronized-stores), or
[persistent](#persistent-stores) when it must also outlive a restart.

## Synchronized stores [pro]

A store whose **Kind** is **Synchronized** keeps one value per key across
the cluster: every key has one owning instance, and every instance reads
and writes the key there. A counter counts once however the load balancer
spreads the requests, and a put that refuses a key already there refuses
it on every instance, so a repeated event is handled once. The instances
must be clustered with each other (the operator sets that up); alone, an
instance owns every key and the store behaves as a local one. Making a
store synchronized needs licensing; without it the setting cannot be
chosen, and a synchronized store whose licence lapses works as a local
one until it is set back.

What it promises, and what it does not:

- The entries are still in memory. An instance that stops loses the keys
  it owned.
- When an instance joins or leaves the cluster, some keys get a new owner
  and start empty there: a counter starts again from zero, and a marker
  is gone.
- If the network splits the cluster in two, each side owns every key it
  sees until the split heals, so a limit counts per side.
- The limits (entries, memory) hold per instance: each instance keeps its
  share of the keys within them.
- A read or a write of a key another instance owns crosses the network,
  so it takes a little longer than a local one, and a large value crosses
  it every time.
- Cache containers and the response cache keep their entries per
  instance even in a synchronized store.
- A value holding a request or response body that is kept in a file (a
  large body) cannot be stored: the file is on one instance's disk, so
  the step fails with `store_invalid_value`.

**When the owner is unreachable** chooses what a call for one of its keys
does until that instance answers again or leaves the cluster:

- **Fail** (the default): the step fails with `store_unavailable`, which
  a try or On error can catch. Nothing is counted twice.
- **Keep locally**: the instance that got the request keeps the key
  itself meanwhile. A rate limit keeps roughly working, but the count or
  the marker is per instance for that time, as in a local store.

Changing a store's kind starts it empty: its entries are not copied to
the new kind.

## Persistent stores [pro]

A store whose **Kind** is **Persistent** keeps its entries in the
database. Every instance reads and writes the same entries, and they are
still there after a restart, so a "seen this before" marker can cover
events days apart, and a quota can count per day or per month. Making a
store persistent needs licensing; without it the setting cannot be
chosen, and a persistent store whose licence lapses works as a local one,
its entries left in the database unread, until it is set back.

What to expect:

- Each write is a database query, which takes longer than an
  in-memory store's. A persistent store suits state that must survive a
  restart; a counter changed on every request is better in a
  [synchronized](#synchronized-stores) or local store. What a read costs
  depends on [where it is answered](#where-reads-are-answered).
- An increment or a put that refuses an existing key is atomic across
  every instance, as in a synchronized store. Increments of one key wait
  for each other.
- The limits (entries, memory) hold for the whole store, not per
  instance.
- If the database does not answer, a step that needs it fails with
  `store_unavailable`, which a try or On error can catch. What works
  without the database is
  [a setting of the store](#during-a-database-outage).
- A cached response's body that is kept in a file cannot be stored;
  cache containers and the response cache keep their entries per
  instance, in memory, even in a persistent store.

**When full** chooses what a new key does when the store holds its most
entries or bytes:

- **Refuse** (the default): the step fails with `store_full`. A key that
  is already there can still be written.
- **Evict**: the entries that expire soonest, then the oldest, are
  removed to make room, up to ten at a time, so that the next new keys
  find room too: a store of a few entries can be left with only the one
  just written. Writing a key that is already there removes nothing.

### Where reads are answered

**Reads** chooses where an instance answers a read of the store:

- **From memory** (the default for a new store): every instance holds the
  whole store, and a read makes no database call. An instance sees its own
  writes at once. A write made on another instance normally arrives within
  moments; each instance also compares its copy with the database every 30
  seconds, which bounds how old a read can be when a message was lost.
- **From the database**: each read asks the database, or answers with what
  the instance read last for as long as **Read cache (ms)** says (1000 by
  default; 0 always asks the database). Stores made before this setting
  existed are set to this.

Writes, increments and puts that refuse an existing key always go to the
database first while it is there. For a read that must never be old, choose
**From the database** with **Read cache** 0. Better still, make the check a
write: a put that refuses an existing key cannot be beaten by another
instance, and a read followed by a write can.

An instance holds at most 100,000 entries and 50 MB of one store, and the
copies count against the memory that the tenant's stores may use. A store
that is too large cannot be read from memory, and its settings say why. One
that grows too large later is read from the database, and refuses during an
outage, until it fits again. Its settings and a
[notification](system-notifications.md) say so.

### During a database outage

**During a database outage** chooses what the store does while the database
is away. It needs [Database offline mode](database-offline-mode.md), which a
super admin turns on for the installation; without it the store refuses,
whatever is chosen here.

- **Refuse reads and writes**: steps that use the store fail with
  `store_unavailable`. For when an old value is worse than none.
- **Read only** (the default): reads are answered from the copy in memory,
  as it was when the outage began. Steps that write fail.
- **Read and write**: writes are made in memory, sent to the other instances
  that can be reached, and stored in the database when it is back.

When writes are stored after an outage, the latest write of a key wins,
whichever instance made it, and a delete counts as a write. Increments are
added up: two instances that each count 5 add 10 to the number in the
database.

Do not choose **Read and write** for payments, locks or anything that must
happen once. Instances that cannot reach each other can both find that a key
is absent and both write it.

- The first writes of an outage, before the instance knows that the database
  is away, fail. That takes some seconds.
- Entries still expire by the clock, and the store's limits hold for the copy.
- An instance keeps its unsaved writes on disk, encrypted, and has them again
  after a restart. One that is killed can lose the last ten seconds of them.

Changing a store's kind starts it empty here too: setting a persistent
store back to local removes its entries from the database.

## Cache containers

A **cache** container holds steps, like a try. The first time it runs
for a key (a miss) its steps run, and the proxy keeps what they did. The
next time (a hit) it does the same again without running them: a
Request step's call is not made, a slow script is not run. Use it around
a lookup that gives the same answer for a while: an exchange rate, a
customer's plan, a token.

What a hit repeats is what the steps changed, as changes:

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

In YAML a cache container is `type: around` with `plugin: response_cache`,
its settings under `configuration` and its steps under `steps`:

| Setting (YAML key under `configuration`) | What it does |
|---|---|
| **Key** (`key`) | A template naming what makes two requests the same. Left empty, it is the method and the full URL, `${method} ${scheme} ${host} ${port} ${path}?${query}`, for example `GET https api.example.com 443 /rates?`: the whole origin is in it, so a pipeline that matches several hosts, ports or schemes never gives one what its steps did for another. The field suggests that default as **Method and full URL (the default)**, and the parts a key can read: `${method}`, `${path}`, `${scheme}`, `${host}`, `${port}`, `${query}`, `${client_ip}`, request headers (`${header.<name>}`), variables, inputs, path parameters and earlier steps' outputs. |
| **TTL (seconds)** (`ttl`) | How long an entry is kept; 0 keeps it until it is evicted. Default: the store's lifetime. |
| **Store** (`store`) | Empty: the entries are the container's own. A store name: they live in that tenant-wide store, where its limits apply, under `$cache/<container id>/<key>`. A container with the same id in another pipeline shares them; a container with another id never reads or overwrites them. A Store step and a script can read and list them (`get`, `list`, `store.get`, `store.list`) and delete them, but never write them. |
| **Skip the lookup when** (`skip_lookup_when`) | Conditions. When they hold, the steps run as on a miss and the entry is written again: a way to refresh it, for example on `Cache-Control: no-cache`. |
| **Keep only when** (`store_when`) | Conditions checked after the steps. When they do not hold, nothing is kept. |
| **Wait (ms)** (`wait_ms`) | How long a request that misses waits for another request already filling the same entry, 0 to 60000; default from the tenant settings, 5000. |
| **Max entries**, **Max value (bytes)**, **Max total (bytes)** (`limits`) | Limits for the container's own entries. A response cache also takes `limits.max_body_bytes` and `limits.spill_threshold_bytes` in the pipeline's definition. |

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

Leave out of the key nothing that changes the answer. A cache whose key
is only `${path}` around a Request step that sends the client's token
gives every client the first client's answer.

Two requests that differ never share a key. In a value, every character
the key's own text holds, and `%`, is written as `%XX`: with the key
`${header.a}:${header.b}`, the values `x:y` and `z` make `x%3Ay:z`,
while `x` and `y:z` make `x:y%3Az`. The parts of a key need text between
them, so `${header.a}${header.b}` is refused on save. A key whose values
hold none of those characters, like the default's
`GET https api.example.com 443 /rates?`, reads as it is in the record,
and on the Stores tab after `$cache/<container id>/` when the container
uses a named store.

Looking up such a key on the Stores tab, or with the `get_store_entry`
tool, shows what the container replays on a hit: per phase, the header
edits as `["set", "Name", "value"]` or `["delete", "Name", null]`, the
variables and step outputs it set, and `last_value` as `["set", value]`
or `"unset"`. A body that is not text shows as its size
(`{"binary_bytes": 512}`).

### Outputs

A step after the container reads `${steps.<cache id>.status}`: `hit`,
`miss` or `bypass`. `key` is the key it used, `age` the entry's age in
seconds on a hit, and `reason` why it was bypassed: `key_unresolved`,
`skip_lookup`, `store_when_false`, `error`, `body_unheld` (its steps
read a body the proxy could not hold), `secret` (a step inside wrote a
`{{secret.NAME}}` reference, which is never kept), `too_large`,
`wait_timeout`, `aborted` (the request it waited for gave up), `dry_run`
or `unavailable` (the container names no store and the run has no tenant
or pipeline to keep its entries under).

### Many requests at once

When requests for the same key arrive together, the first fills the
entry and the others wait for it, at most **Wait** and never past the
pipeline's deadline, then replay its entry. A request that waits too
long, or whose filler fails, runs the steps itself and keeps nothing.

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

A rate looked up once a minute, answered from the cache, in a pipeline
whose path is `/rates/{currency}`:

```yaml
- type: around
  plugin: response_cache
  id: rate
  configuration:
    key: ${path.currency}
    ttl: 60
  steps:
    - id: fetch
      plugin: request
      configuration:
        url: https://rates.example.com/latest?base=${path.currency}
        as_client_id: "<client id>"
        targets:
          - output: body
            to:
              in: vars
              name: rate
```

A whole answer kept per customer, with a Respond inside:

```yaml
- type: around
  plugin: response_cache
  id: profile
  configuration:
    key: ${header.X-Customer}
    ttl: 300
  steps:
    - id: lookup
      plugin: request
      configuration:
        url: https://crm.example.com/c/${var.customer}
        as_client_id: "<client id>"
    - id: answer
      plugin: respond
      configuration:
        status: 200
        body: ${steps.lookup.body}
```

### The response cache

A cache whose only step is **Upstream**, standing alone in
Implementation (or alone in a try there), caches the upstream's
response. Continue cannot be cached by this container; the
[Response cache step](plugin-response_cache.md) caches whatever the
Implementation answers, Continue included.

In the pipeline editor, make one from the **Upstream** card: **Cache its
response** puts a new cache container around the Upstream step where it
stands (inside the try, when it is alone in one), with every setting at
its default, and the cache's card then shows its **Response rules**.
**Remove the cache** on that card takes the cache away and leaves the
Upstream step as it was. Both are draft changes like any other: they
show under **Changes in this draft**, and **Discard draft** undoes them.

* A **GET** or **HEAD** whose key holds a stored response is answered
  from it: the status, headers and body the upstream sent, with an `Age`
  header saying how old it is. The upstream is not called, and the
  recorded exchange says it was answered from the cache.
* Before and After run on every request, hit or miss. The stored
  response is the upstream's as it came, before After changed it; After
  shapes it again for each request.
* On a miss the upstream's response is kept when all of these hold (the
  first three are **Response rules** on the container):
  * its status is one of 200, 203, 204, 301, 404 and 410 (`statuses`);
  * it has no `Set-Cookie` header, unless **Allow Set-Cookie** is on:
    the stored cookie then goes to every request with the same key, so
    turn it on only for a cookie that is the same for everyone, or put
    what tells clients apart in the key;
  * the request was not an authorized one, unless **Cache authorized
    requests** is on, with the same caution: it had no `Authorization`
    header, and no client signed in at a reverse site (by API key, token,
    client certificate or address; the site removes the credential before
    the pipeline runs, so the sign-in is what counts);
  * it is not a 206 Partial Content or an event stream;
  * its body ends within the cache's body limit (default 50 MiB).
* Without a key of its own, the response cache keys on the default,
  `${method} ${scheme} ${host} ${port} ${path}?${query}`, so a pipeline
  that matches several hosts, ports or schemes never answers one with
  another's response. A key you set is used as it is.
* The request's `Accept-Encoding` is part of the key, so a compressed
  body never reaches a client that did not ask for it. The default key
  holds the method, so a HEAD is never answered from a GET's entry. A
  HEAD never stores an entry (its response has no body); under a key
  without the method it is answered from the GET's.
* **Add X-Cache-Status** says on the response what the cache did:
  `x-cache-status: hit` (answered from an entry), `miss` (looked up, not
  found, and kept), or `bypass` (the upstream was called but nothing was
  looked up or kept: an authorized request, a key that does not resolve,
  a refresh by **Skip the lookup when**, or a response the rules refuse,
  such as a 500 or one with `Set-Cookie`). A method the cache never
  keeps, such as a POST, gets no header. The name is written in lower
  case, as every header a pipeline adds is.
* The cache keeps entries for its own lifetime and never serves an
  expired entry.

**The key alone decides who shares an entry.** The response cache does
not read `Cache-Control`, `Vary` or `Expires`. A response marked
`Cache-Control: private` or `no-store`, or one that varies by a header
the key leaves out (`Vary: Cookie`, `Vary: Accept-Language`), is still
kept and served to every request with the same key. Put such a header in
the key (`${header.Accept-Language}`), keep responses that must not be
shared out of the cache, or exclude them with a **Keep only when**
condition on the response (`response_header` `cache-control` contains
`private`). Whatever the response cache does not keep reaches the client
unchanged.

**Large and streamed bodies.** Turning the cache on does not make the
proxy hold a response: the body goes to the client piece by piece as it
arrives, and the cache keeps a copy beside it. A copy larger than the
spill threshold (the container's `limits.spill_threshold_bytes`, else
the tenant's **Spill to file above** on the **Store and cache** card of
[**Performance**](app:/tenants/{tenant}?tenants_tab=performance),
256 KiB) is kept in a file under the tenant's storage directory instead
of in memory; files, like entries, last only until the proxy restarts.
The copy is kept only when the body ended cleanly within the body limit:
the tenant's **Largest cached body** (50 MiB), or the container's
`limits.max_body_bytes` when that is smaller. A body over the limit
still reaches the client whole, and its copy is dropped at once. When
the client goes away, the upstream breaks off or a body step fails,
nothing is kept, and the cache's statistics count a bypass.

A hit sends the stored body as a stream, at the pace the client reads
it, followed by the trailers the upstream sent. Body steps in After run
on every hit as on the miss, on the same terms (a body larger than the
tenant's body inspection limit goes through steps that stream; steps
that need the whole body run without it). On a hit those streaming steps
run over the whole stored body before the first byte goes out.

Requests that miss while the first one is still fetching wait for its
entry, whole, up to the container's **Wait**; they do not join its
stream. Two requests on the same HTTP/2 connection do not wait on each
other: the second goes to the upstream itself.

### The response cache step

The [**Response cache**](plugin-response_cache.md) step caches whatever
the rest of the exchange answers: the upstream, the next pipeline through
Continue, or the pipeline's own steps. It stands in Before with a
**Close** in After and takes this container's settings; a hit skips to
After below the Close, and a miss runs on while the Close keeps the
response as it reached it.

### Invalidating an entry

A Store step with the operation **invalidate** removes the entry a cache
container or a Response cache step of the same pipeline would use.
**Cache** is the container's or the step's id. **Inputs** give the parts of its key that this request does not
have, by the key's own names: for a container with the default key, a
`PUT /customers/7` can drop the cached `GET` of the same origin with

```yaml
- plugin: store
  configuration:
    operation: invalidate
    cache: customer
    inputs:
      method: GET
      query: ""
```

Parts not given come from the request as it is. The step's `deleted`
output says whether an entry was there, `key` which key it used. In a
dry run nothing is removed.

A response cache keeps one entry per `Accept-Encoding` under the same
key. Invalidating it removes all of them, so a client that asks for gzip
and one that asks for nothing both reach the upstream again.

## Complete examples

Each example gives a pipeline's sections in their stored form, as the
MCP tools, the JSON:API and an import take them (see
[Pipelines and steps](pipelines.md#pipelines-and-steps)); the host
pattern and the conditions are left out. A Request step's
`client_id` names the client its call is made as (see
[the Request plugin](plugin-request.md)).

### A counter

Counts the requests each client sends in an hour and tells the upstream
the count in a header. Ten requests at once leave the counter ten higher.

```yaml
before:
  - id: count
    plugin: store
    configuration:
      operation: update
      store: counters
      key: hits:${client_ip}
      mode: increment
      by: 1
      create_if_missing: true
      initial: 0
      ttl: 3600
      targets:
        - output: value
          to:
            in: vars
            name: hits
  - id: tell
    plugin: rewrite
    configuration:
      rewrites:
        - type: headers
          set:
            X-Request-Count: ${var.hits}
implementation:
  - id: continue
    type: continue
after: []
on_error: []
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

```yaml
before:
  - type: try
    id: token
    steps:
      - id: read
        plugin: store
        configuration:
          operation: get
          store: tokens
          key: partner
          targets:
            - output: value
              to:
                in: vars
                name: token
    catches:
      - errors:
          - store_key_not_found
        then: continue
        steps:
          - id: login
            plugin: request
            configuration:
              method: POST
              url: https://auth.partner.example.com/oauth/token
              as_client_id: "<client id>"
              targets:
                - output: body
                  to:
                    in: vars
                    name: login
          - id: keep
            plugin: store
            configuration:
              operation: put
              store: tokens
              key: partner
              ttl: 3000
              from:
                in: vars
                name: login
                path: access_token
          - id: use
            plugin: store
            configuration:
              operation: get
              store: tokens
              key: partner
              targets:
                - output: value
                  to:
                    in: vars
                    name: token
  - id: auth
    plugin: rewrite
    configuration:
      rewrites:
        - type: headers
          set:
            Authorization: Bearer ${var.token}
implementation:
  - id: continue
    type: continue
after: []
on_error: []
```

Requests that arrive together while the token is missing each fetch
one. To fetch it once, put the Request step in a
[cache container](#cache-containers) with the store `tokens` and a
fixed key instead: the others wait for the first.

### Invalidate on PUT

Answers `GET /customers/<id>` from a lookup kept for five minutes, and
drops that entry when the same customer is changed with a `PUT`, so the
next GET looks the customer up again.

```yaml
before:
  - type: choice
    id: by-method
    branches:
      - when:
          - type: method
            operator: equals
            value: GET
        steps:
          - type: around
            plugin: response_cache
            id: customer
            configuration:
              key: ${path}
              ttl: 300
            steps:
              - id: lookup
                plugin: request
                configuration:
                  method: GET
                  url: https://crm.example.com/api${path}
                  as_client_id: "<client id>"
              - id: answer
                plugin: respond
                configuration:
                  status: 200
                  content_type: application/json
                  body: ${steps.lookup.body}
      - when:
          - type: method
            operator: equals
            value: PUT
        steps:
          - id: forget
            plugin: store
            configuration:
              operation: invalidate
              cache: customer
implementation:
  - id: continue
    type: continue
after: []
on_error: []
```

The key is only `${path}`, so the GET and the PUT of one customer
resolve the same key and the invalidate needs no **Inputs**; a key that
holds `${method}` would take `inputs: {method: GET}`. The PUT goes on to
the upstream.

### A response cache with After

Keeps the upstream's answers to `GET` for a minute and shapes each
response in After, hit or miss: the internal `Server` header goes, a
`Cache-Control` for the client is set, and the JSON field `internal` is
removed from the body.

```yaml
before: []
implementation:
  - type: around
    plugin: response_cache
    id: responses
    configuration:
      ttl: 60
      response:
        status_header: true
    steps:
      - id: upstream
        type: upstream
after:
  - id: headers
    plugin: rewrite
    configuration:
      rewrites:
        - type: headers
          remove:
            - Server
          set:
            Cache-Control: public, max-age=60
  - id: strip
    plugin: transform
    configuration:
      actions:
        - action: json_remove
          field: internal
on_error: []
```

The stored copy is the upstream's response as it came, `Server` header
and `internal` field included; After removes them again on every hit.
The first response carries `x-cache-status: miss`, the next ones `hit`
and an `Age`, and their recorded exchanges say the upstream was not
called.
