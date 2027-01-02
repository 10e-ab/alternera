# A persistent pipeline store

Design note, 2026-11-04. Status: built on `claude/persistent-store`, stacked on #595. It builds on the synchronized
kind (#595, `docs/design/SYNCHRONIZED_STORE_DESIGN.md`) and was read against the code on that
branch.

Changed 2027-01-02: a store can be read from a copy in each node's memory, and
has a setting for what it does while the database is away. What follows is the
store as it was first built; the internals guide ("Copies of persistent
stores") describes it now.

## The problem

A named store lives in memory: a restart empties it. The synchronized kind
gives one value per key across the cluster, but it is still in memory, and a
key's value is lost when its owner stops or the membership changes. Some
state has to outlive both:

- a seen-list for payment events whose redeliveries arrive hours or days apart (F6);
- an allow or deny list a pipeline maintains;
- a quota counted per day or per month, not per minute.

`TODO.md` ("Persistent pipeline stores") names Postgres and EKV as candidates.
This note takes Postgres.

## Why Postgres

| | Postgres | EKV |
|---|---|---|
| **Already there** | Yes: every deployment has it, and instances in a cluster already share it | A new dependency, plus a SQLite file and a data volume on every node |
| **Cluster-wide** | By construction: one table, no owners, no ring | Each node holds a full copy; atomic updates need a majority of voters (on two nodes, both) |
| **Atomic operations** | Row locks and `ON CONFLICT` | Compare-and-swap through CASPaxos |
| **Maturity** | Decades old | First released February 2026, at 0.4.8 |
| **Cost per operation** | One or two round trips to the database (~1 ms) | A local read; a write needs consensus |

Postgres wins on everything but latency per operation. The guide will say what
that means: a persistent store is for state that has to survive a restart, and
a hot per-request counter belongs in a synchronized or local store.

## What the store does today

The parts this kind has to fit (see the synchronized note for the full list):

- **Values are JSON-shaped** (`Store.plain/1`): binaries, numbers, booleans, `nil`,
  lists, maps with string keys, and `Jason.OrderedObject`. A map may also
  hold a body handle under `"body"`: `{:inline, binary}` or
  `{:file, path, size}`, a file on one node's disk.
- **Updates have one implementation:** `Store.Ops.apply/3`, which covers replace,
  increment and a shallow `Map.merge`, with `:store_type_mismatch`,
  `:store_key_not_found` and the value cap. The writer and the dry run both call it.
- **`Store.Limits.mode/2`** already picks a store's path: `:local`, or
  `{:synchronized, on_unavailable}`.
- **Stats** (hits, misses, evictions, bypasses) are per-instance counters in
  `Store.Table`.
- **`database_outage_policy`** is not a fit. It decides what happens to an
  exchange while the recording database is away (`:hold`, `:pass` or
  `:refuse`), and the store never consults it. A persistent store therefore
  answers `:store_unavailable` instead, and the step's On error decides, as a
  synchronized store with `on_unavailable: :fail` does.

## The proposal

### A third kind

`StoreConfig.kind` gains `:persistent`, so it reads `one_of [:local, :synchronized, :persistent]`.
`Limits.mode/2` returns `:persistent` for such a row, under the same rules as a
synchronized one:

- only a named store's row counts;
- a scoped tenant (a pipeline test run) stays local;
- a private ref (a cache container) stays local;
- without the licence the store is local.

`on_unavailable` does not apply to the persistent kind: there is no local copy
to fall back to.

### The table

`pipeline_store_entries`, an Ash resource so that `ash.codegen` writes the
migration. The calls made per request go through `Repo` with plain SQL,
because Ash's overhead per call matters on that path.

| Column | Type | |
|---|---|---|
| `tenant_id` | uuid | references `tenants`, `on_delete: :delete_all` |
| `store` | text | the store's name |
| `key` | text | |
| `value` | bytea | see Decision 2 |
| `value_bytes` | integer | the size as the cap measures it |
| `written_at` | timestamptz | the database's `now()` |
| `expires_at` | timestamptz, null | null never expires |

- **Primary key:** `(tenant_id, store, key)`.
- **Index:** a partial index on `expires_at`, where it is not null, for the sweeper.

Times come from the database's `now()`, not from a node's clock: rows are
written from many nodes and read from all of them, so the monotonic times the
in-memory kinds use mean nothing here.

### Operations

| Store call | SQL |
|---|---|
| `get` | `SELECT value, expires_at … WHERE pk AND (expires_at IS NULL OR expires_at > now())` |
| `put` | `INSERT … ON CONFLICT (pk) DO UPDATE SET …` |
| `put` with `if_absent` | `INSERT … ON CONFLICT DO NOTHING`; zero rows means `:store_key_exists`, unless the row there has expired, in which case it is replaced in the same statement (`DO UPDATE … WHERE expires_at <= now()`) |
| `update` | one transaction: `SELECT … FOR UPDATE`, then `Store.Ops.apply/3` in Elixir, then `INSERT … ON CONFLICT DO UPDATE` |
| `delete` | `DELETE … WHERE pk` |
| `clear`, `drop_store` | `DELETE … WHERE tenant_id AND store` |
| `drop_tenant` | covered by the foreign key; the nodes' read copies are dropped |
| `list_keys` | keyset pagination: `WHERE key > $after ORDER BY key LIMIT n` |
| `entries` | `ORDER BY written_at LIMIT n` |
| `stats` (entries, bytes) | `count(*)` and `sum(value_bytes)` for the store |

`update` takes the row lock, so increments on one key queue behind each other
across every node: that is the atomicity. A missing key with
`create_if_missing` is inserted first with `ON CONFLICT DO NOTHING`, then
locked, so two first increments cannot both create it.

Every call has a short timeout (proposed: 2 s, the pool's queue time
included). An error or a timeout is logged and answers `:store_unavailable`.

### Values

- **Body handles:** a `{:file, path, size}` handle is refused (`:store_invalid_value`),
  because the path names a file on one node's disk. An `{:inline, binary}` handle is kept.
- **Size cap:** the tenant's `max_value_bytes` applies, as for the other kinds.

### Limits

`max_entries` and `max_bytes` become cluster-wide for this kind, because there
is one table. Counting rows on every write would cost a query each time, and
keeping a counter row per store would make every insert in a store queue on
that one row. So each node keeps each persistent store's entry and byte counts
for 10 s (`Store.ReadCache.counts/1`), counted again with one `count(*)` when
they are older, and adjusted by this node's own inserts, deletes and
evictions in between. A write of a new key is handled by the store's
`when_full` setting (Decision 1) while the store is over its limit. Within
those 10 s a store can overshoot by what the other nodes write in that time.
The tenant's caps (`tenant_max_entries`, `tenant_max_bytes`) bound memory
and do not apply to these rows.

- **`:refuse`** (default): a new key answers `:store_full`. Updates to keys that
  are there still work.
- **`:evict`**: the write deletes up to 10 rows first, those that expire soonest,
  and then those written longest ago (`ORDER BY expires_at NULLS LAST,
  written_at LIMIT 10`, in the write's transaction). Evictions are counted in
  the instance's stats.

### Read cache

Each node keeps recently read entries of a persistent store in an ETS table
of its own (`:pipeline_store_read_cache`), so a key read on every request costs
a database query only when it is not in the cache.

- **Only `get` reads the cache.** `put`, `if_absent`, `update` and `delete` always
  go to the database, so increments and dedupe stay atomic across the cluster.
  A write drops the key from the writing node's cache too; the next read
  fills it.
- **Misses are cached too.** A key that is not there is remembered as absent,
  so a check for an unknown key does not query every time either.
- **Invalidation:** a write broadcasts `{tenant, store, key}` on a PubSub topic,
  and every other node drops that key, usually within milliseconds. A
  clear, a drop or a kind change broadcasts the whole store.
- **Bounded staleness:** a broadcast can be lost (a node that is cut off, a
  restart in between), so every cached entry also lives at most
  `read_cache_ms` (a store setting, default 1,000 ms; 0 turns the cache off).
  A read can be that old at worst. A read that started before a write and
  finishes after its drop does not put the old value back: every drop
  bumps its store's (or tenant's) generation on the node, and a read
  caches its answer only while the generations it took before asking the
  database are unchanged.
- **Expiry:** a cached entry carries the row's `expires_at` and is not served
  after it, whatever `read_cache_ms` says.
- **Size:** at most 10,000 entries per node, and no value over 64 KiB. When it is full, the entries past their
  `read_cache_ms` are dropped first, then the whole cache.

### Expiry

While the `persistent_store` licence is on, `Store.Sweeper` deletes expired rows in batches of 1,000, through
`DELETE … WHERE ctid IN (SELECT ctid … WHERE expires_at <= now() LIMIT 1000)`.
Any node may run it; two at once only race on rows both would delete. Reads
skip expired rows, so a late sweep is never visible.

### Stats

- **Entries and bytes** come from the table.
- **Hits, misses, evictions and bypasses** stay per-instance counters in
  `Store.Table`, as they are today. The stores tab and the MCP `stats` sum
  them across members, as the synchronized kind already does.

### What else changes

- **`Store`:** a `Store.Persistent` module that answers the calls above. `Store`'s
  routing gains a third branch next to `on_owner`.
- **`StoreConfig`:** two more attributes, `when_full` (`:refuse` or `:evict`) and
  `read_cache_ms` (integer, default 1,000), both for persistent stores only.
  A change of kind to or from `:persistent` clears both sides (Decision 4).
  The `persistent_store` feature gates the kind and the two settings.
- **MCP and Stores tab:** a third Kind option, "Persistent", with its own
  explanation. "When the owner is unreachable" is hidden for it; "When full"
  (Refuse / Evict) and "Read cache (ms)" are shown instead.
- **Licensing:** a feature `persistent_store` in `@valid_features`, in the Pro
  edition alongside `synchronized_store`.
- **Docs:** the internals chapter `interception.adoc`, `multi-instance.adoc`,
  the user guide page `caching-and-store.md`, and `LICENSED_FEATURES.md`.

## Testing

- **Unit tests** against the test database, for:
  - every operation;
  - expiry seen by reads before the sweep;
  - `if_absent` on an expired row;
  - refusing a file handle;
  - `:store_unavailable` when the repo call fails.
- **Concurrency:** 100 tasks increment one key, and the count is 100; two
  first increments with `create_if_missing` create one row.
- **Limits:** a store over `max_entries` refuses a new key once the sweeper
  has refreshed, and still accepts updates to existing keys; with
  `when_full: :evict` it deletes the soonest-expiring rows instead.
- **Read cache:** a write on one node is seen by a read on another after the
  broadcast; with the broadcast suppressed, after `read_cache_ms`; a cached
  entry is not served past its `expires_at`; `read_cache_ms: 0` queries every
  time.
- **Two instances:** the Store simulation's F6 rerun with a persistent seen-list
  across a restart of both instances.

## Decisions

Settled with the user on 2026-11-04:

1. **What happens when the store is full is a setting.** `StoreConfig.when_full`
   is `:refuse` (default; a new key answers `:store_full`) or `:evict` (delete
   the rows that expire soonest, then the oldest). See [Limits](#limits).
2. **Values are `bytea`**, written with `term_to_binary` and read with
   `Plug.Crypto.non_executable_binary_to_term(bin, [:safe])`, which refuses
   new atoms and funs. Every value round-trips exactly, and updates
   keep one implementation, `Store.Ops`, at the cost of two round trips in a
   transaction per update and values that cannot be read in SQL.
3. **Each node has a local read cache**, invalidated by PubSub on every write
   and bounded by `read_cache_ms` (default 1,000 ms) for the broadcasts that
   are lost. Only plain reads use it; writes and updates always go to the
   database. See [Read cache](#read-cache).
4. **Changing a store's kind starts it empty**, as for the synchronized kind.
   No entries are copied.
5. **Pro.** A licensed feature, `persistent_store`.
