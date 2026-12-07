---
title: Store
section: Pipeline plugins
order: 15
summary: Pipeline plugin that does one operation on one key of a named store.
verified: "0.9.0"
---

A **Store** step does one operation on one key of one of the tenant's
[named stores](caching-and-store.md), kept in memory on this proxy
instance unless the store is synchronized or persistent: a counter, a flag, a token kept between requests, or a simple
lock. Add one to a pipeline from [**Pipelines**](app:/pipelines).

```yaml
- plugin: store
  configuration:
    operation: update
    store: counters
    key: hits:${path}
    mode: increment
    by: 1
    create_if_missing: true
    ttl: 3600
    targets:
      - output: value
        to:
          in: vars
          name: hits
```

Pick the **Operation** (`operation`) and the **Store** (`store`) first
(the field suggests the tenant's stores);
the fields below follow the operation. **Key** (`key`), **Default** (`default`), and a **Value** (`value`) whose
**Value is** **Text (a template)** are templates:
`${path}`, `${var.customer_id}`, `${steps.lookup.value}`. A **JSON**
value (an object, a list, a number) is written as it is, and **From**
(`from`, instead of `value`) writes what a place of the exchange holds, a variable or a step's
output, keeping its shape. **TTL (seconds)** (`ttl`) runs from 0, never
expires, to 31,536,000 (a year); left blank, the store's default
lifetime applies.

| Operation | What it does | Outputs | Fails with |
|---|---|---|---|
| get | Reads the key. A missing key gives **Default** when there is one (at most 8,000 bytes as text); the default is not written back. | `value`, `found`, `age` | `store_key_not_found` (missing, no default) |
| put | Writes the key, with an optional **TTL**. With **Only if absent** (`if_absent`) an existing key is left alone. | `written` | `store_key_exists` (only if absent), `store_full` (a new key in a full [persistent store](caching-and-store.md#persistent-stores) that refuses them) |
| update | Changes the key atomically, by its **Mode** (`mode`): **replace** (an existing key only), **increment** (add **By**, `by`, to a number; 1 when left out) or **merge** (an object's fields into a stored object). Increment and merge can **Create if missing** (`create_if_missing`) from an **Initial** value (`initial`; 0 or an empty object when left out). Without a TTL the key keeps its expiry. | `value`, `created` | `store_key_not_found`, `store_type_mismatch`, `store_full` |
| delete | Removes the key. A missing key is not an error. | `deleted` | — |
| list | Returns the store's entries, roughly oldest written first (an entry read while its store was full can have moved to the end), as a list of `key`, `value` and `age`: those whose key starts with **Key prefix** (`prefix`, a template) when one is given, at most **Limit** (`limit`, default 100, up to 1000). It takes no key. | `value`, `count`, `truncated` | — |
| invalidate | Removes the entry a [cache container](caching-and-store.md#cache-containers) of the same pipeline would use. It takes no store or key: it names the **Cache** (`cache`) and gives **Inputs** (`inputs`), see [Invalidating an entry](caching-and-store.md#invalidating-an-entry). | `deleted`, `key` | — |

The outputs go where the step's To list (`targets`) says; `value` is the
default output, so a single target row writes it. Any operation can fail
with `store_value_too_large` (over the store's limits) or
`store_invalid_value` (a bad name or key, a put or update of a key that
starts with `$cache/`, a value that is not plain data, or, in a
synchronized or persistent store, a value holding a body kept in a
file). Every one of these error types can be caught by name in a
[try](pipelines.md#choice-and-try), for example to fall back when a
cached token is missing.

"Atomically" means that ten requests incrementing the same counter at
the same moment leave it ten higher, and that of many puts with **Only
if absent** exactly one succeeds: a simple lock.

A lock entry is an entry like any other: when the store or the tenant
is full, [eviction](caching-and-store.md#limits-and-eviction) can remove
it before its lifetime ends, and the next put with **Only if absent**
then succeeds while the first holder still believes it has the lock. Keep locks in a store of
their own whose limits leave room for every lock you take, and give each
lock a lifetime, so a holder that never deletes it does not keep it
forever.

In a preview, a dry run or a match test, put, update and delete do not
write. They return what the write would have returned, and the step's
record says `skipped: dry_run`. A get reads the store for real.
