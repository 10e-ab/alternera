# A synchronized pipeline store

Design note, 2026-11-04. Status: built on `claude/synchronized-store-design`. Read against the code
at c6a2b4ed4.

## The problem

A pipeline store lives in node-local ETS (`Pipelines.Store`, spec 062 D1). On
two nodes a key can hold two values, a delete reaches only the node that ran
it, and a counter counts per node (`multi-instance.adoc`). The Alternera Store
simulation measured what that costs:

- **F23:** a Store counter limited to 120 calls a minute let 226 through on two
  nodes.
- **F6:** 13 deliveries of one payment event across two nodes settled it twice;
  a seen-list in the store holds only on the node that wrote it.

`TODO.md` ("Clustered and persistent pipeline stores") names two new kinds next
to today's: **synchronized** (in memory, one value per key across the cluster)
and **persistent** (shared and kept through restarts). This note designs the
synchronized kind. The persistent kind is a later note; [Persistent, later](#persistent-later)
records what the research found for it.

## What the store does today

The parts a cluster-wide kind has to keep:

- **Reads** (`Store.get/4`, `lookup/3`) run in the caller's process, straight
  from ETS (`Store.Table`).
- **Writes** go to the tenant's `Store.Writer`, one of a `PartitionSupervisor`'s
  children chosen by the tenant id. One process per tenant makes put-if-absent,
  replace, increment and merge atomic without a lock, and keeps the entry and
  byte counters and the CLOCK eviction.
- **Limits** (`Store.Limits`) are resolved in the caller, from the call's
  overrides, the store's `StoreConfig` row, the tenant settings and the
  defaults. `max_entries` and `max_bytes` are per instance. The rows are cached
  per node for 30 s; a change invalidates only the node that made it.
- **Times** in a row (`written_at`, `expires_at`, `last_read`) are monotonic,
  so they mean something only on the node that wrote them.
- **The sweeper** (`Store.Sweeper`) removes expired rows every 10 s through the
  tenant's writer.
- **Three kinds of store ref** use the same tables: a named store
  (`{:named, name}`), a cache container's private entries
  (`{:private, pipeline_id, version, container_id}`), and a pipeline test run's
  scoped tenant (`Store.Scope`).
- **Callers:** the Store step (`Plugins.Store`), Lua `store.*`
  (`Plugins.Script.StoreApi`), the plugin SDK's store (`Pipelines.PluginStore`),
  the response cache (`ResponseCacheStores`), the MCP store tools and the
  stores tab.

## Options considered

| Approach | What it gives | Why or why not |
|---|---|---|
| **Hash ring, one owner per key** | Every node computes the same owner; all operations on a key run in one process on that node | Chosen. It is the usual BEAM design and keeps our `Store.Writer` as it is |
| Nebulex `Partitioned` adapter | The design above, as a cache library (ExHashRing, `:pg`, RPC to the owner) | Close, but its cache API has no `if_absent`, merge, limits per store or tenant, or the response body handles; we would wrap or bend it. We borrow its design instead |
| Cachex `Router.Ring` | The same, inside Cachex | Same reason |
| EKV (Chris McCord, 0.4.8) | Every node holds all data in SQLite; last write wins, or per-key compare-and-swap by CASPaxos | Not this kind: last-write-wins loses concurrent increments, and compare-and-swap needs a majority of voters (both of two nodes). A candidate for the persistent kind |
| Raft (Ra, Khepri, ram) | Strong consistency, on disk | Needs a majority for every write, stable identities and disk: too heavy for a rate limit |
| CRDTs (DeltaCrdt, Phoenix.Tracker) | Convergent replicated state | A counter converges, but there is no atomic `if_absent`, so dedupe cannot be built on it |

## The proposal

### A kind per named store

`Pipelines.StoreConfig` gains `kind`, `:local` (default) or `:synchronized`.
Only named stores have a kind:

- a cache container's private entries stay local (they may hold a response
  body in a file on this node's disk, and `TODO.md` keeps cache containers
  node-local);
- a pipeline test run's scoped tenant stays local, so a run never reaches
  another node;
- a store with no `StoreConfig` row is local.

The kind rides on the cache `Store.Limits` already keeps of a tenant's rows, so
finding it costs a read of an ETS row the caller fetches anyway.

The kind is a Pro feature (`Licensing.feature_enabled?/1`, a new feature
flag). Saving `:synchronized` without it is refused.

### Who owns a key

- Each node that runs the store joins one `:pg` group in a scope of its own
  (`:alternera_store_ring`) once its tables and writers are up, so a node is
  never an owner before it can answer.
- A `Store.Ring` process per node monitors the scope (`:pg.monitor_scope/1`,
  as `StreamBuffer.ClusterRelay` does) and keeps an ExHashRing ring of the
  members' nodes. Lookups read the ring from ETS or `persistent_term` in the
  caller, without a call.
- The owner of an entry is the ring's node for `{tenant, name, stored_key}`.
  The tenant's writer on the owner node does every write to it, exactly as
  today.
- Without distribution the ring has one member, and every key is local.

`:pg` rather than `:net_kernel.monitor_nodes/1`, because a node that is
connected but still booting must not own keys yet. That matters when
`DNSCluster` connects nodes before the store is up.

### How a call is routed

`Store` keeps its public functions. After `key_parts/3` it asks the ring for the
owner:

- **This node:** today's path, unchanged: reads from ETS, writes to the local
  writer.
- **Another node:** one `:erpc.call/5` to the owner, to public `Store`
  functions (`lookup_here/3`, `call/2`, `lifetime_here/1`) that run the same
  local read or writer call there. The timeout is today's 5 s
  `@call_timeout`. A failure (`:noconnection`, timeout, `:undef` during a
  rolling deploy) is logged and returns `{:error, :store_unavailable}`, the
  error callers already handle, unless the store falls back to a local entry
  ([decision 1](#decisions)).

What crosses the wire must be data, not closures:

- `update/5` sends the writer a `build` function today. It becomes the
  entry's metadata (readable key and kind), and the writer builds the entry.
- `%Limits{}` is resolved in the caller, as today, and sent as a struct. The
  caller's node is where the database and a test sandbox are.

Hit and miss counters are bumped on the owner, so a store's stats count each
operation once.

### Operations on many keys

`clear/2`, `delete_prefix/3`, `entries/3`, `list_keys/3`, `list_stores/1`,
`stats/2`, `drop_store/2` and `drop_tenant/1` go to every member with
`:erpc.multicall/5`, and their results are merged:

- counts are summed;
- `entries/3` merges by age and is truncated at the limit across nodes;
- `list_keys/3` pages per node, with a cursor that maps each node to its last
  sequence number;
- a member that does not answer is logged, and the result says it is partial.

### Limits and eviction

`max_entries` and `max_bytes` stay "on one instance", as `StoreConfig` documents
them today: each owner holds only its share of the keys and evicts within that
share. With `n` nodes a store can hold up to `n` times its limit. A cluster-wide
cap would need a coordinator, for no gain in what F6 and F23 need.

### Time

An entry never leaves its owner, so its monotonic times stay correct. `age_s`
and `ttl_s` are computed on the owner and returned as numbers.

### When membership changes

- **A node joins:** the ring moves about `1/n` of the keys to it. Those keys
  start empty on the new owner. The old owner's rows are unreachable; the
  sweeper drops rows of synchronized stores this node no longer owns.
- **A node leaves cleanly:** its keys move to the others, empty.
- **A node fails:** calls for its keys fail with `:store_unavailable` until
  `:pg` drops it. A closed connection drops it at once; a silent one takes up
  to the distribution tick time (`net_ticktime`, 60 s by default).

A counter that resets, or a dedupe window that reopens, on a scale event is the
price of an in-memory store without replication. `TODO.md` accepts it. Handing
rows over on a clean shutdown (remaining lifetime in ms rather than a monotonic
time) can come later if it is missed.

### Split brain

Each side of a partition builds a ring of the members it sees, and owns every
key there. A limit then counts per side, and dedupe can let one repeat through
per side. That is today's behaviour, limited to the length of the partition.
`multi-instance.adoc` says so.

### What the network carries

- One round trip per operation on a key another node owns. On one network
  that is well under a millisecond. Reads of local keys still take no call.
- Values travel over Erlang distribution, which carries one connection
  between two nodes. A large value delays everything behind it, including the
  `ClusterRelay` batches.
- Values keep the tenant's `max_value_bytes` ([decision 2](#decisions)).

### What stays node-local

- Cache containers and their single flight (`Store.Flight`).
- The Throttle and Circuit breaker guards (`Pipelines.Guards`). The ring could
  later give a guard one owner node too, but that is not part of this note.
- Local stores, which stay the default.

## What changes

| Where | Change |
|---|---|
| `mix.exs` | `{:ex_hash_ring, "~> 7.0"}` (MIT, 7.0.0) |
| `Pipelines.StoreConfig` | `kind` and `on_unavailable` attributes; Pro check on save; migration via `mix ash.codegen` |
| `Store.Limits` | Carries the kind, and invalidates on every node through PubSub, so a kind change does not leave two nodes routing a key two ways for 30 s |
| New `Store.Ring` | The `:pg` scope, membership and the ring; a child next to the writers and the sweeper in `Pipelines.ProxyHook` |
| `Store` | Routing by kind and owner; the `update` message without a closure; fan-out for the operations on many keys |
| `Store.Writer` | Builds the entry for `update` itself |
| `Store.Sweeper` | Drops rows of synchronized stores this node does not own |
| Stores tab and MCP store tools | Show the kind; a synchronized store's stats summed across nodes |
| Store config form | A segmented control for the kind, with the Pro badge |
| `docs/internals/chapters/multi-instance.adoc` | The per-node list says what the synchronized kind shares and what it does not |
| `docs/user/caching-and-store.md` | The kinds, what a synchronized store promises, and what it does not (scale events, partitions, limits per node) |
| `TODO.md` | The synchronized half moves out when it ships |

## Testing

- Unit tests with a ring that is set by hand: routing, the closure-free
  update, the merged results of the many-key operations.
- Two- and three-node tests with `:peer`, as
  `cluster_relay_two_nodes_test.exs` and `releases_two_nodes_test.exs` already
  do:
  - concurrent increments from every node add up;
  - `if_absent` refuses a second writer on another node;
  - a member that stops makes its keys `:store_unavailable`, then empty once
    `:pg` drops it;
  - with `on_unavailable: :local`, the same keys are served locally meanwhile,
    and the local rows go once the owner answers.
- The Alternera Store simulation, two nodes:
  - F23: the counter of 120 a minute lets 120 through, not 226;
  - F6: 13 deliveries settle the event once.
- A load test of a synchronized counter, to measure the cost of the remote
  call against today's local write.

## Persistent, later

The research for the persistent kind, to start that note from:

- **Postgres:** what `TODO.md` proposes. Every node shares it, it survives
  restarts, and the database outage policy already covers it. The cost is a
  database round trip per operation, which is a lot for a per-request counter.
- **EKV:** every node keeps a full copy in SQLite on its own disk. Writes are
  last-write-wins by default, with compare-and-swap per key by CASPaxos. Atomic
  increments need the compare-and-swap path, and with it a majority of
  `cluster_size` voters: on two nodes, both. It is young (first released
  February 2026, 0.4.8), and a container needs a data volume. Worth a second
  look once it reaches 1.0.

## Decisions

Settled with the user on 2026-11-04:

1. **When the owner is unreachable, a setting per store decides.**
   `StoreConfig` gains `on_unavailable`, `:fail` (default) or `:local`:
   - `:fail` answers `:store_unavailable`, and the step's On error decides. The
     guarantee holds.
   - `:local` reads and writes the key on the caller's own node until the
     owner is back. A rate limit keeps approximately working while the cluster
     heals; counts and dedupe split per node for that window, as a local store
     does. The fallback is logged when the owner is marked unreachable, and the
     sweeper drops the local rows once the owner has answered for 60 s.
2. **Values keep the tenant's cap.** A synchronized store obeys the same
   `max_value_bytes` as a local one. The guide says that large values in a
   synchronized store cross the network on every remote read and write.
3. **A store with no `StoreConfig` row is always local.** No tenant setting
   chooses a default kind.
4. **Changing a store's kind starts it empty.** The entries of the old kind are
   not copied: a change to the row's kind (a new synchronized row, or one
   removed) clears the store on every member node
   (`Store.clear_on_every_node/2`), so no node's old rows become values.
   A write routed by the old kind before a node hears of the change can
   still land after the clear; the internals guide says where it ends up.
