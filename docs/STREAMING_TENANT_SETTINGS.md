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

Body **assertions** are deliberately not a source: an assertion runs after its
test has already matched, and the codec captures that one exchange's body on
demand (`capture_request_body_for_assertions/4`). Only a matcher or condition,
which must see the body *before* a decision, forces tenant-wide buffering.

When true, the streaming forwarder allocates an `InspectionBuffer` on every
exchange. When false, the streaming forwarder forwards bytes without ever
buffering — the cheapest possible path.

## `streaming_bridge_h1_to_h2` and compression

**Type:** `:auto | :force_on | :disabled`
**Default:** `:auto` (bridge engages on ALPN/protocol mismatch)

The bridge does **not** change content-coding negotiation. The request
translator forwards `accept-encoding` verbatim (`HeaderTranslator`), response
DATA is forwarded verbatim with `content-encoding` intact, and inspection
(`InspectionBuffer`) and recording (`BodyStorage.decompress_response_body`)
each decompress their own copy. A compressed upstream body therefore costs no
extra upstream bandwidth on a bridged exchange compared with the direct paths.

If bridging itself is unwanted, set `streaming_bridge_h1_to_h2: :disabled`;
protocol-mismatched requests then follow `bridge_refusal_action`.
## Telemetry

- `[:reactive_proxy, :path_selector, :decision]` — emitted with `decision:`
  `:streaming | :legacy` and a `reason:`; the only `:legacy` reasons left are
  `:h2c_upgrade_deferred` and `:protocol_mismatch`.
- `[:reactive_proxy, :streaming, :body_inspection, :buffered]` — fires when an
  inspection buffer completes (`:complete` outcome).
- `[:reactive_proxy, :streaming, :body_inspection, :skipped]` — fires when an
  inspection buffer is abandoned mid-stream with a reason
  (`:over_cap | :over_time | :encoding_unsupported`).
