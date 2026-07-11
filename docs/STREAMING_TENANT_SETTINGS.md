# Streaming Tenant Settings

Settings introduced by feature **023-streaming-proxy** that govern the streaming
forwarding path. All three live on `ReactiveProxy.Accounts.Tenant`.

## `body_inspect_max_bytes` *(operator-tunable)*

**Type:** `:integer` (bytes)
**Default:** `1_048_576` (1 MiB)
**Min:** `0`

Per-tenant cap on how much of a request or response body the streaming forwarder
will buffer in memory for **body inspection** — i.e. matchers, predicates, and
inline assertions that need to look inside the body to fire.

Bodies *forward* regardless of this value; the cap only governs how much the
proxy is willing to hold in RAM to make body-aware features work. Above the cap,
body inspection is skipped for that exchange and the request/response is
forwarded normally (without firing body-dependent matchers).

The cap is measured against **decoded** bytes. The streaming forwarder runs
chunks through gzip/deflate/br/zstd decoders incrementally so a small wire-size
body that decompresses to >cap stops being inspected mid-stream once decoded
size crosses the threshold.

### When to raise it

Raise when:
- Tenants have rules/mocks/tests that match against bodies > 1 MiB and operators
  observe `[:reactive_proxy, :streaming, :body_inspection, :skipped]` telemetry
  with reason `:over_cap` more than they want.
- API workloads include large JSON payloads (e.g. bulk endpoints) that legitimately
  need body matching.

### When to lower it

Lower when:
- Memory pressure is observed with `body_inspection_required: true` tenants that
  see large bodies.
- The tenant's matchers only inspect small bodies (typical REST APIs).

### Memory implications

The streaming forwarder allocates **one** inspection buffer per in-flight
request *and* per in-flight response when the tenant has
`body_inspection_required: true`. Worst-case in-flight memory for a tenant is
approximately:

```
2 × concurrent_streams × body_inspect_max_bytes
```

(2× because request and response are buffered independently.) For a tenant with
1,000 concurrent streams and the default 1 MiB cap, this is ~2 GiB of
worst-case headroom — but in practice most exchanges complete well below the
cap and release the buffer immediately on stream end.

Set `body_inspect_max_bytes: 0` to disable inspection entirely (functionally
equivalent to `body_inspection_required: false`).

## `body_inspection_required` *(derived, do not set manually)*

**Type:** `:boolean`
**Default:** `false`

Derived flag, written by `ReactiveProxy.Settings.TenantFlags.compute/1` (T030)
whenever a tenant's rule/mock/test set changes. True when **any** of the
following exists:

- A routing rule with a body predicate
- A mock with a `request_body*` matcher
- A test with an inline body assertion on a mocked request

When true, the streaming forwarder allocates an `InspectionBuffer` on every
exchange. When false, the streaming forwarder forwards bytes without ever
buffering — the cheapest possible path.

The backfill script `priv/repo/scripts/backfill_tenant_streaming_flags.exs`
populates this flag for existing tenants on first deploy of feature 023.

## `body_mutation_required` *(derived, do not set manually)*

**Type:** `:boolean`
**Default:** `false`

Derived flag, written by `ReactiveProxy.Settings.TenantFlags.compute/1` (T030).
True when any tenant rule **mutates** a body (transforms, replaces, or
synthesizes payload).

The streaming path cannot mutate bodies (it forwards bytes verbatim by design).
When this flag is true, the rule compiler also sets
`force_parse_reserialize: true` so `PathSelector` (T039) routes the tenant to
the legacy parse-and-reserialize path. Removing all body-mutating rules
re-clears the flag and lets the tenant migrate back to streaming.

## `streaming_bridge_h1_to_h2` — compression trade-off

**Type:** `:auto | :force_on | :disabled`
**Default:** `:auto` (bridge engages on ALPN/protocol mismatch)

Responses crossing the H1→H2 bridge are always **uncompressed**: the request
translator strips `accept-encoding` before forwarding upstream
(`HeaderTranslator.h1_to_h2/3`). The bridge forwards response DATA frames
verbatim and cannot decompress on the fly, so allowing the upstream to
compress would (a) break body-matching rules/spies that inspect the response
and (b) hand the inbound H1 client a `content-encoding` it never asked for.

Operator consequence: tenants pushing high-throughput compressible payloads
(JSON/HTML APIs) through bridged exchanges see higher upstream bandwidth than
on the direct H1→H1 or H2→H2 paths. If that cost matters more than bridging,
set `streaming_bridge_h1_to_h2: :disabled` (protocol-mismatched requests then
follow `bridge_refusal_action`) or ensure the upstream is reachable over
HTTP/1.1 so the bridge never engages.

## Relationship to `force_parse_reserialize`

`force_parse_reserialize` (an operator-settable flag, pre-existing) is the
**migration lever**: setting it true keeps a tenant on the legacy path even
when streaming would otherwise be eligible. The two derived flags above are
**automatic gates**: `body_mutation_required` triggers `force_parse_reserialize`
implicitly because streaming is functionally incapable of doing what those
tenants need.

## Telemetry

- `[:reactive_proxy, :path_selector, :decision]` — emitted with `decision:`
  `:streaming | :legacy` and a `reason:` covering `force_parse_reserialize_set`,
  `body_mutation_required`, `protocol_mismatch`, etc.
- `[:reactive_proxy, :streaming, :body_inspection, :buffered]` — fires when an
  inspection buffer completes (`:complete` outcome).
- `[:reactive_proxy, :streaming, :body_inspection, :skipped]` — fires when an
  inspection buffer is abandoned mid-stream with a reason
  (`:over_cap | :over_time | :encoding_unsupported`).
