---
title: The pipeline store
section: Traffic control
order: 11
summary: Named key-value stores a tenant's pipelines and scripts share, kept in memory on each proxy instance, for counters, flags, lookups and values one request leaves for the next.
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
Keys are text; a key over 1024 bytes is stored under its SHA-256, so
keys built from long URLs never fail. Values are plain data: text,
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

The outputs go where the step's To list says; `value` is the default
output, so a single target row writes it. Any step can fail with
`store_value_too_large` (over the store's limits) or
`store_invalid_value` (a bad name or key, or a value that is not plain
data). Every one of these error types can be caught by name in a
**try**, for example to fall back when a cached token is missing.

"Atomically" means that ten requests incrementing the same counter at
the same moment leave it ten higher, and that of many puts with **Only
if absent** exactly one succeeds: a simple lock.

In a preview, a dry run or a match test, put, update and delete do not
write. They return what the write would have returned, and the step's
record says `skipped: dry_run`. A get reads the store for real.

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
tenant's totals. From there an admin can look
up a key, delete one, clear a store, and set a store's lifetime, limits,
description and **Secret** flag. The settings are kept in the database
and shared by every instance; the entries are not.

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
