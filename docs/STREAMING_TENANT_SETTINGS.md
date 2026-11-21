# Streaming Tenant Settings

Settings introduced by feature **023-streaming-proxy** that govern the streaming
forwarding path. All live on `AlterneraProxy.Accounts.Tenant`.

## `body_inspect_max_bytes` *(operator-tunable)*

**Type:** `:integer` (bytes)
**Default:** `1_048_576` (1 MiB)
**Min:** `0`

Per-tenant cap on how much of a request or response body the streaming forwarder
will buffer in memory for recording, spy buffering, inline body assertions, and
pipeline body transformations (when `body_transformations_enabled` is on).
It does **not** govern body-condition matching for pipelines and tests — that is
`body_match_max_bytes`, below, gated by the separate `body_matching_enabled`
switch.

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
- Tests assert on request or response bodies larger than 1 MiB and operators
  observe `[:alternera_proxy, :streaming, :body_inspection, :skipped]` telemetry
  with reason `:over_cap` more than they want.
- Bridged exchanges are recorded with truncated response bodies.

### When to lower it

Lower when:
- Memory pressure is observed on tenants with large recorded/spied bodies.
- The tenant's assertions only inspect small bodies (typical REST APIs).

### Memory implications

The streaming forwarder allocates **one** buffer per in-flight request *and*
per in-flight response that needs recording, spy buffering, or an inline
assertion. Worst-case in-flight memory for a tenant is approximately:

```
2 × concurrent_streams × body_inspect_max_bytes
```

(2× because request and response are buffered independently.) For a tenant with
1,000 concurrent streams and the default 1 MiB cap, this is ~2 GiB of
worst-case headroom — but in practice most exchanges complete well below the
cap and release the buffer immediately on stream end.

A pipeline may raise the cap for the bodies its steps transform
(`Pipeline.body_max_bytes`, 0 for as much as the instance allows). Such a body is not
held in memory past the tenant's `spool_threshold_bytes` (default 1 MiB): the
rest is written to the body storage directory while the steps run, so for
exchanges such a pipeline matches the per-buffer figure above is at most
`spool_threshold_bytes`, plus the step's result, which is in memory (a step
returns its rewritten body whole). No held body is larger than the
`held_body_max_bytes` proxy setting (`ALTERNERA_PROXY_HELD_BODY_MAX_BYTES`,
default 1 GiB), which a limit of 0 means: a body past it is refused (413 for a
request, 502 for a response) whatever the pipeline's `over_limit` says. The
instance-wide `held_memory_budget_bytes` proxy setting
(`ALTERNERA_PROXY_HELD_MEMORY_BUDGET_BYTES`, default a quarter of system
memory, 0 = off) bounds the sum of the in-memory parts of those held bodies
across all tenants, and `held_disk_budget_bytes`
(`ALTERNERA_PROXY_HELD_DISK_BUDGET_BYTES`, default half the free space of the
body storage directory at start, 0 = off) the sum of their files: a hold
that would pass either is not taken. A pipeline that bypasses then lets the
body through untouched; one that refuses answers a request 503 with
`Retry-After: 2`, and a response 502. A body step over 64 KiB also runs in its own process under
a heap limit of 16 words per body byte (at least 128 MiB): the step reads the
whole body into that process, so a step that parses a large body cannot grow
the connection's process. Three places still hold up to 16 MiB in memory
(`Defaults.in_memory_hold_max_bytes/0`): a body a hold cannot spool (a mock's
answer, the pipeline preview), the part already read of a body that crosses
a limit which bypasses (so a limit of 0 or above 16 MiB must refuse), and what one
chunk of a compressed body decodes to.

The tenant's own `body_inspect_max_bytes` keeps its 2 MiB ceiling: it also
sizes the spy and bridged-recording buffers, which do not spool.

A non-positive `body_inspect_max_bytes` falls back to
`BodyStorage.inline_threshold()` rather than disabling buffering outright.

## `body_matching_enabled` *(operator-tunable)*

**Type:** `:boolean`
**Default:** `false`

When `true`, a pipeline or a test (mock or spy) may match on the request
body: the proxy buffers a request body, up to `body_match_max_bytes`, before
running the pipelines, for a request whose method, host, path, headers and query
already satisfy a pipeline or test that has a body condition (`request_body`,
`request_body_json`, `request_body_xml`) and whose body decides which pipelines
run (`AlterneraProxy.Pipelines.BodyMatch`) or which test matches
(`AlterneraProxy.Testing.BodyMatch`). A body read for the pipelines is the one the
tests are matched on. When `false` (the default), no request body is buffered
for matching and body conditions never match.

Turning this on costs memory and latency: every such request body is held in
memory until matching completes, and the upstream does not see the request
until the client has finished sending it. Body **assertions** are unaffected
either way: an assertion runs
after its test has already matched, and the codec captures that one
exchange's body on demand (`capture_request_body_after_match/4`).

A `AlterneraProxy.Testing.Test` create/update is validated
(`Testing.Validations.BodyConditionNeedsOtherCondition`) so a mock or spy
cannot be body-only: an enabled body condition needs at least one other
enabled condition (method, host, path, header or query), so buffering only
ever happens for requests that can otherwise already be narrowed down. A
pipeline whose conditions are body conditions only is refused unless its
host pattern names one host (`Pipelines.Changes.ValidateConditions`).

## `body_match_max_bytes` *(operator-tunable)*

**Type:** `:integer` (bytes)
**Default:** `65_536` (64 KiB)
**Min:** `1`

Largest request body, in bytes, the proxy buffers before matching a test with
a body condition (only relevant when `body_matching_enabled` is `true`). A
larger body is forwarded without being matched on its content: body
conditions fail for that request, and it is matched on the rest of its head.
Over HTTP/2 a body without a `content-length` is not buffered for matching
either. Distinct from `body_inspect_max_bytes` above, which governs
recording on bridged exchanges, spy buffering and body assertions.

## `body_transformations_enabled` *(operator-tunable)*

**Type:** `:boolean`
**Default:** `false`

When `true`, the body actions of a pipeline's Transform steps
(`AlterneraProxy.Plugins.Transform`, `Plugins.Transform.Body`) are
applied. The request or
response a pipeline with one matched is held in memory, up to
`body_inspect_max_bytes`, decoded (gzip, deflate, br, zstd), rewritten,
re-compressed with its original coding and sent with a new `Content-Length`
(`AlterneraProxy.Proxy.Streaming.BodyRewrite`). This is the most expensive
setting on this page: every such exchange loses streaming, and the upstream
(for a request) or the client (for a response) sees nothing until the whole
body has arrived.

A body over the cap (or one the pipeline would make larger than it), one in a
coding the proxy cannot decode, a request without a body, a 206 response, a HEAD/204/304 response or a `text/event-stream`
response is forwarded untouched. The pipeline execution records what became
of the body transformations under `summary.body`. When `false`, body
transformations are skipped and bodies stream; the pipelines' other
transformations still apply.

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

- `[:alternera_proxy, :path_selector, :decision]` — emitted with `decision:`
  `:streaming | :refuse` and a `reason:`; the `:refuse` reasons are
  `:h2c_upgrade_deferred` and `:protocol_mismatch`.
- `[:alternera_proxy, :streaming, :body_inspection, :buffered]` — fires when an
  inspection buffer completes (`:complete` outcome).
- `[:alternera_proxy, :streaming, :body_inspection, :skipped]` — fires when a
  body is not read, or an inspection buffer is abandoned mid-stream, with a
  reason (`:over_cap | :over_time | :encoding_unsupported`, and
  `:no_content_length` over HTTP/2).
