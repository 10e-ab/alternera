# Open proxy findings from conformance testing

Date: 2026-08-23. **Nothing here is fixed except F8 and F13.** These are defects
and decisions the conformance suites surfaced, written down so they can be
worked on independently of the suites that found them.

F12 and N4 were measured on 2026-08-23 by `http11probe-forward`. F13
was measured on 2026-08-23 by the `h2spec-forward` spike
([H2SPEC_FORWARD_PLAN.md](H2SPEC_FORWARD_PLAN.md) §2) and fixed the same
day; F14 and F15 are what the finished `h2spec-forward` suite measured
once it could run — the three HTTP/2 findings here, all on the forward
door.
F1–F6 and N1 were measured on 2026-08-22 by the `http-garden-reverse`
differential suite against the plain reverse listener, across three runs
with an identical failing set; F7, F8 and N2 by `http-garden-forward`
against the forward proxy port the same day (all of F1–F6 reproduce
there). F9–F11 and N3 were measured on 2026-08-23 by
`http11probe-reverse`, which asserts RFC 9110/9112 rather than comparing
us with other proxies, across two runs with an identical failing set.
Each finding names the case(s) that prove it, so a fix can be verified by
re-running just those.

Facts marked **(inferred)** are reasoning from the code, not measurements —
they are the parts to check first, not to trust.

## How to reproduce any of this

```bash
./conformance/http_garden_prepare.sh
```

```bash
TEST_TENANT_ID=<system-test-tenant-uuid> ./conformance/run_conformance.sh http-garden-reverse --cases "ours/*chunk* trophy/03-cr-in-chunk-ext"
```

```bash
TEST_TENANT_ID=<system-test-tenant-uuid> ./conformance/run_conformance.sh http-garden-forward --cases "trophy/14* trophy/20* trophy/06* ours/space-before-colon"
```

For the normative findings (F9–F11), which need their own one-time
preparation:

```bash
./conformance/http11probe_prepare.sh
```

```bash
TEST_TENANT_ID=<system-test-tenant-uuid> ./conformance/run_conformance.sh http11probe-reverse --cases "RFC9112-7.1-MISSING-HOST COMP-HOST-EMPTY-VALUE SMUG-CHUNK-NEGATIVE COMP-NO-1XX-HTTP10"
```

For the HTTP/2 findings (F14, F15), which need the same `/etc/hosts` line
and SSRF allowlist entry as `http11probe-forward`:

```bash
TEST_TENANT_ID=<system-test-tenant-uuid> ./conformance/run_conformance.sh h2spec-forward --cases "http2/6.5.2 http2/6.9 http2/8.2"
```

The case detail in the report carries the raw bytes every proxy emitted,
which is the actual evidence. Reading guide and full baseline:
[CONFORMANCE_TESTING.md](CONFORMANCE_TESTING.md).

## Summary

| # | Finding | Cases | Severity |
|---|---|---|---|
| [F1](#f1) | Chunk-size lines: leading `+`/`-` and surrounding whitespace (including CR) accepted, then forwarded verbatim | 5 | **High** |
| [F2](#f2) | `Transfer-Encoding: ,chunked` and duplicate `Transfer-Encoding` accepted, then forwarded verbatim | 2 | **High** / Medium |
| [F3](#f3) | Bare CR forwarded inside header values | 1 | Medium |
| [F4](#f4) | obs-fold continuation lines forwarded verbatim | 1 | Low–Medium |
| [F5](#f5) | Unknown HTTP minor version forwarded verbatim | 1 | Low |
| [F6](#f6) | `Connection` (and `Keep-Alive`) forwarded to the upstream | 0 — quirks only | Medium (spec) |
| [F7](#f7) | **Forward door:** field lines with no colon, a NUL, a high byte, or whitespace before the colon are accepted and forwarded verbatim; `Name : n` is read as `Name` and a missing body is waited for | 4 | **High** |
| [F8](#f8) | **Recording:** a non-UTF-8 header name made a whole insert batch retry forever — **FIXED 2026-08-22** | 1 | was High (operational) |
| [F9](#f9) | **We answer `421` where RFC 9112 requires `400`** — a missing, empty or malformed `Host` is not a misdirected request | 5 | Medium |
| [F10](#f10) | **A client-side framing error is reported as `502 upstream unreachable`** — we blame the backend for bytes the client sent | 7 | Medium |
| [F11](#f11) | **We send `100 Continue` to an HTTP/1.0 client** (RFC 9110 §10.1.1 MUST NOT) | 1 | Low–Medium |
| [F12](#f12) | **Forward door:** oversized header names and values are forwarded, where the reverse listener answers `431` | 3 | Medium |
| [F13](#f13) | **Forward door, HTTP/2:** the client's SETTINGS was not ACKed until the first HEADERS arrived — a client that completes the handshake first hung (RFC 9113 §6.5.3 MUST) — **FIXED 2026-08-23** | 43 of 44 `generic` (timeout) | was Medium |
| [F14](#f14) | **Forward door, HTTP/2:** an `http://` upstream is dialled with **h2c prior knowledge**, so an HTTP/1.1-only origin gets `502` — the reverse door bridges the same shape | preflight; whole suite | Medium |
| [F15](#f15) | **Forward door, HTTP/2:** the HEADERS peek loop ACKs SETTINGS without validating any parameter, and ignores the connection-level frames it does not need | 9 | Medium |
| [N1](#n1) | We refuse bare-LF request heads that every reference accepts | 1 | Not a bug |
| [N2](#n2) | The forward door routes absolute-form by its authority and ignores `Host` | 1 | Not a bug |
| [N3](#n3) | Four cases where the normative suite and the differential suite disagree — and the normative one is right | 4 | Not a bug |
| [N4](#n4) | The forward door answers `CONNECT` with `200 Connection established`, which a server-tester scores as a failure | 1 | Not a bug |

**On severity.** None of these is an exploit on its own. Each is a *desync
primitive*: it only matters when the next hop reads the same bytes
differently than we do. That is also exactly why they are worth fixing — a
proxy's job is to make sure that cannot happen, and the whole class of
request-smuggling attacks lives in the gap.

They share one shape, which is worth naming once: **we accept something
lenient, and then forward the original bytes unchanged.** Either half alone
would be safe. Accepting leniently and re-emitting canonically would be
safe. Refusing would be safe. Accepting and forwarding verbatim hands the
disagreement to the backend.

---

## F1 — Chunk-size line parsing is too lenient {#f1}

**Cases:** `ours/plus-chunk-size`, `ours/minus-chunk-size`,
`ours/tab-chunk-size`, `trophy/24-ws-chunk-size`,
`trophy/03-cr-in-chunk-ext`.

Five of the eleven failures, and **one function**.

**Where:** [`H1ChunkedDecoder.parse_chunk_size/1`](../lib/reactive_proxy/proxy/streaming/h1_chunked_decoder.ex#L226)

```elixir
[hex_part | _] = String.split(line, ";", parts: 2)

case Integer.parse(String.trim(hex_part), 16) do
  {n, ""} when n >= 0 -> {:ok, n}
  _ -> :error
end
```

Two independent leaks:

* `String.trim/1` strips leading and trailing whitespace — **including
  `\r`** — so `\t5`, `           0` and `2\r\r` all become valid sizes.
* `Integer.parse/2` accepts a leading sign, so `+5` and `-0` parse.

RFC 9112 §7.1 is `chunk-size = 1*HEXDIG`: no sign, no padding, and the only
thing allowed after it is a `;` chunk-ext.

**What we do with it.** We accept the line *and forward it verbatim* — the
raw wire bytes go to the upstream unchanged (the chunked pump forwards the
consumed bytes as-is; only the recording/inspection views unwrap). So the
upstream receives `+5\r\nhello\r\n0\r\n\r\n` and gets to have its own
opinion about it. All three reference proxies answer `400`.

`trophy/03-cr-in-chunk-ext` is the one that shows why this matters. Its
payload hides a second request behind a `2\r\r;a` chunk-size line:

```
POST / HTTP/1.1 / Host: a / Transfer-Encoding: chunked
2\r\r;a
02
41
0

GET /bad_path/pwned HTTP/1.1 ...
```

We forward the whole thing, smuggled request included. haproxy, nginx and
pound all refuse it. Upstream rates this bug class **High** and lists it
against Akamai CDN, Apache Traffic Server and Google Cloud's Classic
Application Load Balancer.

**What is NOT wrong** (checked, so the fix does not over-correct): `0x`
prefixes (`trophy/19`, `-0x0`), longest-valid-prefix sizes
(`trophy/07`), non-hex garbage (`trophy/02`) and bare-LF chunk terminators
(`trophy/13`) are all correctly refused today. A trailing space (`5 `) is
accepted by us *and* by all three references, so it is not a differential —
tightening it is optional.

**Suggested fix.** Validate the hex run directly rather than normalising
first — reject anything that is not `1*HEXDIG` before the optional `;`:

```elixir
case hex_part do
  <<_, _::binary>> = hex ->
    if hex =~ ~r/\A[0-9a-fA-F]+\z/, do: parse_hex(hex), else: :error
  _ -> :error
end
```

Keep the existing `{n, ""}` strictness for the numeric conversion. The
existing unit tests for `0x`/prefix/garbage rejection should be unaffected.

**Scope — wider than the reverse listener.** The same decoder parses
**upstream response bodies** in
[`H1Connection`](../lib/reactive_proxy/proxy/streaming/h1_connection.ex#L1399),
so the leniency is not confined to the request direction or to the reverse
path: it applies to the forward proxy on `:8888` too, and to responses
coming back from an upstream. The response-direction consequence (a lenient
upstream desyncing us against our own client) is **(inferred)** — it
follows from the shared decoder, but no case measures it yet. Worth an
explicit test when fixing.

**Verify with:**

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh http-garden-reverse --cases "ours/*chunk-size trophy/24-ws-chunk-size trophy/03-cr-in-chunk-ext"
```

All five should go green; `ours/trailing-space-chunk-size` should stay green
either way.

---

## F2 — `Transfer-Encoding` list parsing and duplicates {#f2}

**Cases:** `trophy/09-comma-chunked` (`alone`),
`trophy/25-te-te` (`alone-lenient`).

**Where:** [`H1PoolForwarder.chunked_final_te?/1`](../lib/reactive_proxy/proxy/streaming/h1_pool_forwarder.ex#L2405)

```elixir
te |> String.downcase() |> String.split(",") |> List.last() |> String.trim() == "chunked"
```

Taking only the **last** comma-separated token means `,chunked` — whose
first coding is the empty string — reads as plain `chunked`. We then frame
the body as chunked and forward the header **unchanged**, so a hop that does
not read `,chunked` as chunked sees an unframed body. haproxy answers `400`,
nginx answers `501`. Upstream rates this **High** and lists it against Azure
CDN and nghttpx.

Duplicate `Transfer-Encoding: chunked` headers (`trophy/25`, upstream risk
**Medium**) are likewise accepted and both forwarded; all three references
refuse. RFC 9112 §6.1 allows a recipient to treat the field as a list, but
forwarding two copies leaves the ambiguity for the next hop to resolve
differently. Upstream lists this one against Pound — which refuses it in our
runs, so it has evidently been fixed there since.

**Suggested fix.** Parse the full coding list and require it to be exactly
one coding, `chunked` — an empty token is a parse error, not an ignorable
element. Reject a request carrying more than one `Transfer-Encoding` header,
alongside the existing duplicate-`Content-Length` and `TE`+`CL` rejections
in [`validate_request_head_framing/2`](../lib/reactive_proxy/proxy/streaming/h1_pool_forwarder.ex#L2224)
— that function is already the right home and already returns `400 + close`
for this family.

Note the neighbours are already correct and should stay that way:
`ours/te-gzip` and `ours/te-chunked-gzip` (final coding not `chunked`) are
refused today and pass.

---

## F3 — Bare CR forwarded inside header values {#f3}

**Case:** `trophy/10-cr-in-value` (`invalid`).

We forward `Invalid-Header: this\rvalue\ris\rinvalid` to the upstream
verbatim. haproxy and nginx answer `400`; pound answers `500`. The garden's
own validity rule (tchar-only names, no CR/LF/NUL in values) marks our
emitted request invalid, which is why this case is tagged `[invalid]`
rather than by cluster.

**Where:** there is no guard on the verbatim H1→H1 path. `reject_forbidden_octets/1`
([h1_pool_forwarder.ex:1606](../lib/reactive_proxy/proxy/streaming/h1_pool_forwarder.ex#L1606))
only runs over header lists that the **rule engine rebuilt** — its own
comment says "verbatim client headers never pass through here, so there is
no fidelity cost", which is precisely the gap. The H1→H2 bridge *is*
protected: [`HeaderTranslator.validate_regular_fields/1`](../lib/reactive_proxy/proxy/streaming/bridge/header_translator.ex#L141)
rejects the same octets. So the exposure is the H1→H1 verbatim path only.

**Why it matters.** A CR in a value is a response-splitting / header-
injection primitive against any hop that treats bare CR as a line break.
RFC 9110 §5.5 excludes CR and LF from field values outright.

**Tension to resolve, not just a patch.** Rejecting CR conflicts with the
verbatim-forwarding design that the whole H1 path is built around (see
[BYTE_FAITHFUL_FORWARDING.md](BYTE_FAITHFUL_FORWARDING.md)). The two honest
options are to refuse the request at parse time (what haproxy and nginx do)
or to keep forwarding and accept that we are a transparent pipe for an
injection primitive. This is a decision, and it should be made deliberately
rather than by adding a guard where one happens to fit.

---

## F4 — obs-fold continuation lines forwarded verbatim {#f4}

**Case:** `ours/obs-fold` (`unparseable`).

Given `X: 1\r\n 2\r\n` we forward both lines unchanged. The three
references disagree with each other and with us: haproxy joins the value
(`x: 1   2`), pound drops the continuation, nginx answers `400`. We are the
only one that passes the fold through.

obs-fold is deprecated by RFC 9112 §5.2, which says a proxy MUST either
reject the message or replace each fold with spaces before forwarding —
"forward it unchanged" is specifically not on the list, because the next hop
may attribute the continuation to a different field than we did.

Note our *parsed* view already ignores continuations (they have no colon, so
`Http1Head.parse_headers/1` drops them), which means the proxy's own
understanding of the request and the bytes it forwards already disagree.
That gap is the finding.

**Suggested fix.** Follow the RFC: replace the fold with SP when building
the upstream header block, or refuse. Either brings us into a cluster.

---

## F5 — Unknown HTTP minor version forwarded verbatim {#f5}

**Case:** `ours/version-1-32` (`alone`).

`GET /test HTTP/1.32` is accepted by both of our inbound parsers and the
request line goes upstream **unchanged**. nginx accepts it too but rewrites
the version to `HTTP/1.1`; haproxy and pound answer `400`. We end up alone
because we are the only one that forwards `HTTP/1.32` onward.

Upstream rates the server-side version of this bug **None** ("Use case:
???"), and it is hard to build an attack from. It is listed because it is a
one-line difference and because emitting a version we do not implement is
gratuitous: we speak HTTP/1.1 to the upstream regardless.

**Suggested fix.** Normalise the version in
[`upstream_request_line/4`](../lib/reactive_proxy/proxy/streaming/h1_pool_forwarder.ex#L2338),
which already rewrites absolute-form targets to origin-form and is the
natural home. Low priority.

---

## F6 — `Connection` and `Keep-Alive` forwarded to the upstream {#f6}

**Cases: none — this one is invisible in the case matrix.** It shows only
in `observations.quirks`, and that is the interesting part.

The probed quirks from the baseline run:

```
reactive_proxy  added=[X-Forwarded-For, X-Forwarded-Host, X-Forwarded-Proto]
                removed=[X-Forwarded-For, X-Forwarded-Host]
haproxy         added=[]  removed=[connection]
nginx_proxy     added=[]  removed=[connection]   trashed=[Host]
pound           added=[]  removed=[X-Forwarded-For]
```

Both haproxy and nginx probe as `removed=[connection]`. We do not. Measured
directly with `Connection: keep-alive, X-Hop`:

```
through us:       Connection: keep-alive, X-Hop   X-Hop: secret   Keep-Alive: timeout=5
through haproxy:  connection: X-Hop               x-hop: secret   keep-alive: timeout=5
```

haproxy strips the standard tokens from `Connection` (and the header
entirely when only those remain). Neither proxy strips the
connection-*named* hop header, so that part is not a difference.

**Where:** [`@upstream_strip_request_headers`](../lib/reactive_proxy/proxy/streaming/h1_pool_forwarder.ex#L84)
is `~w(proxy-authorization proxy-connection)` — `connection` and
`keep-alive` are not in it.

**Why the case is green.** `probe/connection-named-hop` passes because the
quirk normalisation that makes the comparison fair — "haproxy removes
`connection`, so ignore that field when comparing" — absorbs exactly this
difference. This is the suite's own version of the Autobahn lesson: a green
matrix does not mean the run found nothing, and the quirks table is where to
look.

**Two separable issues:**

1. **Spec.** RFC 9110 §7.6.1: an intermediary MUST remove the `Connection`
   header field and every field it names before forwarding. We do neither.
2. **Pooling (inferred, worth measuring).** A client's `Connection: close`
   reaching a **pooled** upstream connection asks the origin to close a
   socket `H1ConnectionPool` intends to reuse. The likely outcome is
   connection churn rather than corruption — `H1Connection` reads the
   response's keep-alive state
   ([`response_head_keep_alive?/2`](../lib/reactive_proxy/proxy/streaming/h1_connection.ex#L1290))
   and the pool drops a worker whose socket closed — so this is probably
   waste, not a bug. It has not been measured. Do that before deciding how
   much it matters.

**Careful with the fix.** Reverse mode injects `X-Forwarded-*` and rewrites
`Host` already, so there is a precedent for editing the upstream header
block; but stripping hop-by-hop headers on the *forward* path changes what a
recorded exchange looks like, and recordings are a product surface. Check
what the monitor should show before changing what the wire carries.

---

## F7 — The forward door forwards malformed field lines verbatim {#f7}

**Cases:** `trophy/14-colon-less-line`, `trophy/20-nul-header-line`,
`trophy/06-high-byte-header-name`, `ours/space-before-colon` — all green on
`http-garden-reverse` (refused `400` by `ReverseProxy.Ingress`), all red on
`http-garden-forward`. Every reference answers `400` to the first three;
pound forwards the fourth.

**What happens.** The forward port has no strict parser in front of the
forwarder. The front-door peek (`HttpProxyServer.peek_request_headers/1`)
and `Http1Head.parse_header_lines/1` are deliberately lenient — a line
without a colon is *dropped* from the parsed view, not fatal — and the
forwarder then sends the original `headers_block` bytes upstream
(`H1PoolForwarder`, the verbatim send path). So:

* `Te\nst: test` (a bare LF inside a field name), `a:b\0` (NUL), and
  `Header\x85: v` go upstream exactly as received. Our parsed view does not
  contain them; the next hop's does, or it rejects the request, or it
  reads them some third way.
* `Content-Length : 34` is parsed as `Content-Length` (whitespace before
  the colon is not rejected), so the proxy believes a 34-byte body follows.
  The corpus case sends none. The proxy **waits**, and the garden's window
  expires with nothing emitted (`silent`). RFC 9112 §5.1: a server MUST
  reject such a message or replace the whitespace-containing name.

**Why it matters.** F1–F4 are "we accept, then forward verbatim" in the
body framing; this is the same shape in the head, and the head is where
the *next* framing decision is made. A client that can put a field line on
the wire that we drop and the origin honours has a header-injection
primitive; `Content-Length : n` in particular is read as a length by us and
as a junk line by a strict hop, which is a request-boundary disagreement.

**Where.** `lib/reactive_proxy/proxy/streaming/http1_head.ex`
(`parse_header_lines/1`, `header_lines/1`) and the front-door
`parse_peeked_head/1`. The strict grammar already exists in
`ReverseProxy.Ingress` (via `:erlang.decode_packet`); the forward door
needs the same refusal for field lines that are not `token ":" OWS value`,
and the forwarder must never emit a line it dropped from its parsed view.

**Verify with:** the four cases above on `http-garden-forward` go
`alone-strict`/pass; the reverse suite must not move.

## F8 — A non-UTF-8 header name stalled an ExchangeBuffer batch forever {#f8}

**FIXED 2026-08-22, the same day** (uncommitted with the forward suite).
Kept here because the forward suite is what found it, and because the
second half of the fix is a policy change worth knowing about:

1. `RecordingRetry.classify/1` now classifies the client-side encode
   errors — `Jason.EncodeError` (the jsonb extension runs the JSON encoder
   in the client; this is the exception the `\x85` header actually raised)
   and `DBConnection.EncodeError` — as `:poison`, so the existing row-by-row
   salvage runs: batchmates land, the bad row is quarantined loudly.
   Verified live: `Bulk insert of 89 records rejected … salvaging
   row-by-row` → one `QUARANTINED poison row`, 88 recorded, no loop.
2. **Retry is now bounded for every recording buffer.** A row that keeps
   failing with a "transient" error for longer than
   `config :reactive_proxy, :recording_retry, max_age_ms:` (default 10
   minutes) is quarantined on its next failure, under its own log line and
   telemetry (`:bulk_insert_retry_exhausted`, `:retry_exhausted_quarantined`).
   This is the backstop for the next exception the classifier does not
   know. A database that is merely down keeps its rows: salvage re-inserts
   each row, and only rows that STILL fail after the window are dropped —
   loudly, never silently. Before this, "never drop" meant "retry forever",
   and one request with one high byte could pin a batch until restart.

**What happened.** `trophy/06-high-byte-header-name` on
`http-garden-forward` (the reverse door never records it: it refuses
first). **Not a garden verdict** — seen in the proxy's own log during the
run.

**What happens.** The exchange is recorded with the raw header name
`"header\x85"`. Postgrex cannot encode that binary as `text` and raises
`DBConnection.EncodeError` ("invalid byte 0x85 in …") on the bulk insert.
`RecordingRetry.classify/1` has clauses for `DBConnection.ConnectionError`
and for `Postgrex.Error` (server errors, by SQLSTATE class) and defaults
everything else to `:retriable` — so `ExchangeBuffer.apply_flush_result/4`
logs "hit a transient error, keeping for retry" and tries again on the
next pass, one second later, forever. Measured: 544 warnings in
`logs/debug.log` within ten minutes, and every row that shares the
poisoned chunk (up to the batch size) stays in ETS with it.

**Why it matters.** One request with one high byte in a header name —
client-reachable on the forward port — wedges a slice of the recording
buffer and emits a warning per second until the node restarts. The
salvage path that exists for `:poison` (row-by-row insert, quarantine the
bad row, land the rest) is exactly what should run here; it is skipped
because the exception is client-side and has no `pg_code`.

**Where.** `lib/reactive_proxy/proxy/recording_retry.ex` (`classify/1`,
`salvage_row_by_row/5` with `exhausted?`, `max_age_ms/0`) and the
`:retriable` branch of each buffer (`ExchangeBuffer`,
`WebSocketMessageBuffer`, `WebSocketSessionBuffer`, `TestExecutionBuffer`).
Still open, separately: whether header names should be sanitised (or stored
as bytea) before they reach a `jsonb`/`text` column at all — today the
exchange with the `\x85` header is simply not recorded.

**Verify with:** run `trophy/06` on the forward suite and watch
`logs/debug.log` — one "rejected … salvaging row-by-row" line and one
"QUARANTINED" line, then silence. Unit: `test/reactive_proxy/proxy/recording_retry_test.exs`.

## F9 — `421` where RFC 9112 requires `400` {#f9}

**Cases:** `RFC9112-7.1-MISSING-HOST`, `COMP-HOST-EMPTY-VALUE`,
`COMP-HOST-WITH-USERINFO`, `RFC9112-3-CR-ONLY-LINE-ENDING`,
`MAL-H2-PREFACE` (reverse listener).

Five different malformed request heads all get the same answer:

```
GET / HTTP/1.1\r\n\r\n                    → HTTP/1.1 421 Misdirected Request
GET / HTTP/1.1\r\nHost: \r\n\r\n            → HTTP/1.1 421 Misdirected Request
GET / HTTP/1.1\r\nHost: user@probe\r\n\r\n  → HTTP/1.1 421 Misdirected Request
```

RFC 9112 §3.2 is explicit: a request with no `Host`, or with more than one,
or with an invalid field value, **must** be answered `400 Bad Request`.
`421 Misdirected Request` means something else entirely — "this
connection reached a server that cannot produce a response for this
authority" — and it is what the reverse listener correctly returns for a
`Host` naming a site it does not serve (the feature 026 ingress contract).

The mechanism is a missing distinction rather than a wrong constant.
[`Ingress.route_by_host/3`](../lib/reactive_proxy/reverse_proxy/ingress.ex)
asks `SiteCache.match/1` and answers `421` on `:no_match` — and a head
with no `Host`, an empty one, or one that never parsed all arrive at that
branch as "a host that matches no site". A client error is being reported
as a routing outcome. A client that follows RFC 9110 §15.5.22 may retry a
`421` on a fresh connection; retrying a request with no `Host` will fail
identically forever.

`MAL-H2-PREFACE` (`PRI * HTTP/2.0`) and `RFC9112-3-CR-ONLY-LINE-ENDING`
land here for the same reason: the head never parsed into a usable
`Host`, so the missing-host path answered. `421` is a misleading
description of both.

**Severity: Medium.** No desync — every one of these is refused, which is
the safe direction. It is a wrong status code on the reject path, worth
fixing because `421` invites a client retry that cannot succeed.

**Adjacent, same shape:** `MAL-LONG-METHOD` (a 200-byte method) is
answered `431 Request Header Fields Too Large`. The method is not a
header field; `400` is the answer RFC 9112 §3 asks for.

---

## F10 — A client framing error is reported as `502 upstream unreachable` {#f10}

**Cases:** `SMUG-CHUNK-UNDERSCORE`, `SMUG-CHUNK-HEX-PREFIX`,
`SMUG-CHUNK-MISSING-TRAILING-CRLF`, `SMUG-CHUNK-SPILL`,
`SMUG-CHUNK-NEGATIVE`, `SMUG-CHUNK-BARE-CR-TERM`, `SMUG-CHUNK-LF-TERM`
(reverse listener).

```
POST / HTTP/1.1
Host: probe:8080
Transfer-Encoding: chunked

-1
hello
0

  → HTTP/1.1 502 Bad Gateway
    Upstream request failed for 127.0.0.1:49493 - upstream unreachable
```

The chunk-size line is invalid. We do not reject it: we forward it, the
origin cannot frame it and closes, and we report that to the client as
the **upstream** being unreachable. The upstream was reachable, answered,
and was right to give up.

This is [F1](#f1) observed from the response side, and it is why the
normative suite is worth having next to the differential one — the garden
compares emitted requests and never looks at what the client is told.

Two things are wrong and they are separable:

  1. **We should have rejected the request.** `400`, per RFC 9112 §7.1
     (`chunk-size = 1*HEXDIG`). That is F1, and fixing F1 fixes these
     seven cases outright.
  2. **Even with F1 unfixed, `502 upstream unreachable` is the wrong
     description.** The failure is that the message framing was invalid,
     and blaming a named backend address in the body of an error the
     *client* caused is both misleading in a log and a small information
     leak (the response quotes `127.0.0.1:49493`).

**Severity: Medium.** Safe direction — the request does not reach the
origin intact — but it makes a client-side defect look like an
infrastructure incident, which is how real outages get misdiagnosed.

---

## F11 — `100 Continue` sent to an HTTP/1.0 client {#f11}

**Case:** `COMP-NO-1XX-HTTP10` (reverse listener).

```
POST / HTTP/1.0
Host: probe:8080
Expect: 100-continue
Content-Length: 5

hello
  → HTTP/1.1 100 Continue
    HTTP/1.1 200 OK …
```

RFC 9110 §10.1.1: *"A server that receives a 100-continue expectation in
an HTTP/1.0 request MUST ignore that expectation."* HTTP/1.0 has no
interim responses, and a 1.0 client that does not understand `100
Continue` reads it as the response — with a status line it cannot match,
and a second response still on the wire.

`maybe_handle_100_continue/2` in
[`h1_pool_forwarder.ex`](../lib/reactive_proxy/proxy/streaming/h1_pool_forwarder.ex)
emits the interim on seeing the expectation and strips the header, without
consulting the request version. The fix is one guard on `parsed.version`
— and RFC 9110 says to ignore the expectation, so the `Expect` header
should keep being stripped either way.

**Severity: Low–Medium.** Needs an HTTP/1.0 client that sends
`Expect: 100-continue`, which is rare — but the failure mode is a
desynchronised response stream, which is the expensive kind.

**Adjacent:** two cases hang rather than decide —
`SMUG-CHUNK-EXT-LF` (`5;\nhello`) and `SMUG-CHUNK-LF-TRAILER`
(`0\r\n\n`) wait for bytes that will never arrive until the client
times out. Both are RFC-May, so neither is a violation; a bounded wait
would still be better than an unbounded one.

---

## F12 — The forward door forwards oversized header fields {#f12}

**Cases:** `MAL-LONG-HEADER-NAME`, `MAL-LONG-HEADER-VALUE`,
`MAL-LONG-METHOD` (forward proxy port; measured 2026-08-23 by
`http11probe-forward`).

```
GET / HTTP/1.1
Host: probe:18080
AAAA…(8 KB of header name)…: value

  reverse listener → HTTP/1.1 431 Request Header Fields Too Large
  forward door     → forwarded to the upstream, which answered 200
```

The reverse listener enforces a header-size limit and answers `431`. The
forward door's lenient head peek does not: it hands the whole oversized
field to the upstream. `MAL-LONG-METHOD` is the same shape with the
method rather than a field.

This is [F7](#f7)'s family — "the forward door accepts and forwards what
the reverse door refuses" — but a distinct mechanism: F7 is about
malformed *grammar*, this is about missing *limits*. It is also the more
operationally awkward half: a limit that exists at one front door and not
the other means the protection an operator thinks they have depends on
which port the traffic arrived on, and an upstream with a smaller limit
than ours will be the one to reject — after we have already spent the
bytes.

**Severity: Medium.** No desync. It is a resource-exhaustion surface
pushed onto the backend, and an inconsistency between two doors that are
supposed to enforce the same policy.

---

## F13 — The forward door's H2 handshake never ACKs SETTINGS before the first request {#f13}

**Cases:** every h2spec case that performs a handshake — 43 of the 44
`generic` cases timed out in the 2026-08-23 spike (forward proxy port,
h2c prior knowledge, relayed from `127.0.0.3`); the only pass was
`generic/1/1`, which sends the preface and nothing else. The origin
answered **zero** requests. Reproduced without h2spec with a raw socket:

```
client → PRI * HTTP/2.0…  SETTINGS (empty)
server → SETTINGS (12 bytes)  WINDOW_UPDATE
         … 2 s of silence; no SETTINGS ACK …
```

On every forward-door H2 entry point — plain h2c
(`http_proxy_server.ex` `handle_http2_connection/4`), h2c inside the TLS
leg (`tls_leg_h2c/5`) and the CONNECT-MITM inner H2 (`connect.ex`) —
`Http2Handler.attempt_streaming_forward/4` sends the server preface and
then **reads until the first HEADERS** to learn `:authority` before
handing the connection to `H2HolderCodec`. Until that HEADERS arrives
the peek loop is the H2 endpoint, and it answers PING and nothing else;
the client's SETTINGS is ACKed only when the codec later replays the
buffered bytes (`handle_inbound_frame({:settings, false, _})`).

RFC 9113 §6.5.3: once the settings are applied "the recipient MUST
immediately emit a SETTINGS frame with the ACK flag set". A client that
waits for that ACK before opening a stream — h2spec does, by reading its
`handshakeAsClient` loop — never sends a request, and the peek loop waits
for a request that is never coming. Each side is waiting for the other.

Why it stayed hidden: curl, browsers, Mint, Go's client and the
companion relay's load tests all send HEADERS immediately after their
SETTINGS, as RFC 9113 §3.4 permits, so every h2c path exercised so far
never needed the ACK first. The reverse listener is unaffected: it starts
the codec at byte 0 and has no peek stage — which is also why the reverse
`h2spec` suite passes 101 cases while the forward door passes one.

The same peek stage was predicted to own a second, larger block of reds
once this was fixed (every h2spec case whose trigger precedes the first
HEADERS — the plan's §9 guessed 20–35). Measured with the finished suite
on 2026-08-23: **nine**, and they are [F15](#f15).

**Severity: Medium.** No desync, no crash, one connection. But it is a
MUST on every HTTP/2 entry point of the main proxy port, it makes the
product hang for strictly conformant clients, and it hides the rest of
the forward door's H2 behaviour behind a timeout.

**Fixed 2026-08-23** (plan §3.2-A): the peek loop answers PINGs and
SETTINGS in wire order (`ack_control_frames_inline/3`) and passes the
codec `prefix_settings_acked: n`, so the replayed prefix SETTINGS are
applied but not ACKed twice. Re-measured the same way: the raw probe sees
`SETTINGS, WINDOW_UPDATE, SETTINGS+ACK`; h2spec `generic` through the
relay is **44 / 44** with the origin answering 114 requests. Pinned by
`test/reactive_proxy/proxy/http2_handler_peek_handshake_test.exs` and the
"prefix SETTINGS … not ACKed again" case in `H2HolderCodecTest`. What the
fix deliberately leaves for the suite to measure: plan §3.3.

---

## F14 — A cleartext upstream is dialled with h2c prior knowledge, so an HTTP/1.1 origin gets a 502 {#f14}

**Cases:** the `h2spec-forward` preflight, and — before the runner started
pinning the tenant — the whole suite. An inbound h2c `GET http://origin/`
through the forward port, with an origin that speaks only HTTP/1.1:

```
client → h2c preface, SETTINGS, HEADERS(:authority origin:18081)
proxy  → 502 "Upstream connect failed for origin:18081 - upstream unreachable"
origin →  … answered THREE requests, none of them an HTTP request …
```

The three "requests" are the origin's parser being handed
`PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n`, once per retry.

`H2HolderCodec.bridge_auto_engages?/4` sends an H2 connection to the
H2→H1 translator when any of three things hold: the request is for a
**reverse-proxy site with a plaintext upstream** (feature 026, FR-022), an
`:explicit` bridge policy names the wire pair, or the tenant allows no H2
outbound at all. A forward-proxy request for an `http://` URL matches none
of them, so the holder dials the upstream with **h2c prior knowledge** —
and a cleartext dial has no ALPN to fall back from. The origin answers the
preface as if it were a request, the SETTINGS exchange never completes, and
the connection is reported as a failed dial. Neither
`outbound_protocol_preference: http1` nor `http2_fallback_to_http1: true`
changes it.

The reverse door's carve-out exists because "origins behind a reverse
proxy overwhelmingly speak HTTP/1.1" (its own comment). The same is at
least as true of arbitrary `http://` origins reached through a forward
proxy, where the operator has no site configuration to state a preference
with — and where the TLS case is already handled: `H2AlpnCache` remembers
upstreams that did not negotiate `h2`. There is no equivalent for
cleartext, so every such connection pays the failure again.

Workaround, and what the suite does: narrowing the tenant's
`allowed_outbound_protocols` to `[http1, https1]` engages the bridge and
the same request returns `200` from the origin, one request, no retries.
`h2spec-forward` pins that for the duration of a run and records it under
`observations.upstream_leg`, so the two h2spec baselines differ by the
DOOR rather than by which upstream leg happened to work.

**Severity: Medium.** Not a desync and not a hang: it fails fast and
closed. But it is a whole class of upstream — cleartext HTTP/1.1 origins,
which is most of them — unreachable over inbound HTTP/2 on the main proxy
port unless the tenant is configured out of the default, and the failure
names the wrong party ("upstream unreachable" when the upstream answered).

---

## F15 — The HEADERS peek loop ACKs SETTINGS blind and ignores the rest {#f15}

**Cases:** nine, all differing from the reverse listener in the
`h2spec-forward` baseline of 2026-08-23:

| case | what it sends | reverse | forward |
|---|---|---|---|
| `http2/6.5.2/1` | `SETTINGS_ENABLE_PUSH` other than 0 or 1 | `GOAWAY(PROTOCOL_ERROR)` | ACK |
| `http2/6.5.2/2` | `SETTINGS_INITIAL_WINDOW_SIZE` above the maximum | `GOAWAY(FLOW_CONTROL_ERROR)` | ACK |
| `http2/6.5.2/3–4` | `SETTINGS_MAX_FRAME_SIZE` below the initial / above the maximum | `GOAWAY(PROTOCOL_ERROR)` | ACK |
| `http2/6.9.2/3` | `SETTINGS_INITIAL_WINDOW_SIZE` overflowing an existing window | `GOAWAY(FLOW_CONTROL_ERROR)` | ACK |
| `http2/6.9/1`, `6.9.1/2` | `WINDOW_UPDATE` overflowing the flow-control window | `GOAWAY` | timeout |
| `http2/8.2/1` | a client-sent `PUSH_PROMISE` | `GOAWAY(PROTOCOL_ERROR)` | timeout |
| `http2/3.5/2` | an invalid connection preface | `GOAWAY(PROTOCOL_ERROR)`, then close | close, no GOAWAY |

All nine send their trigger frame **before the first HEADERS**, so all nine
are answered by `Http2Handler`'s peek loop
(`do_read_until_first_headers/6`) rather than by `H2HolderCodec`. The peek
exists only to find `:authority` before the codec — which is 1:1 with an
upstream — can be started, and it is a second, minimal H2 endpoint: since
the F13 fix it answers PING and SETTINGS in wire order, and that is all.
`validate_settings/1` lives in the codec, which has not been started yet,
so the ACK goes out without a single parameter being looked at; every other
connection-level frame is passed through the router and ignored, and the
case waits out its timeout.

The consequence is not "h2spec is unhappy". A peer that sends
`SETTINGS_INITIAL_WINDOW_SIZE: 2^31` gets an ACK saying we applied it, and
then the codec starts and applies its own view of the settings — the two
endpoints on our side of one connection do not agree about what was
negotiated, and the client was told the first one's answer.

Two fixes are on the table, and this measurement is what sizes them
([H2SPEC_FORWARD_PLAN.md](H2SPEC_FORWARD_PLAN.md) §3.2-B): teach the peek
to validate before ACKing and to answer the handful of connection-level
errors it currently ignores, or delete the second endpoint — start the
codec at byte 0 with a "deferred upstream" state that resolves at the
first HEADERS. The plan predicted 20–35 red cases and got **nine**, which
argues for the first.

**Severity: Medium.** No desync and no crash: every one of these is a
connection the peer opened in order to be told it was wrong. But five of
them are an ACK for settings we never applied, which is a lie on the wire,
and it is the main proxy port's HTTP/2 entry for all three transports
(plain h2c, h2c in the TLS leg, CONNECT-MITM inner H2).

---

## N1 — We refuse bare-LF request heads; every reference accepts them {#n1}

**Case:** `trophy/16-bare-lf-head` (`alone-strict`).

`GET / HTTP/1.1\nHost: a\nConnection: close\n\n` gets a `400` from us.
haproxy, nginx and pound all accept it and normalise the head to CRLF.

**This is almost certainly correct as it stands.**
[`Http1Head.malformed_first_line?/1`](../lib/reactive_proxy/proxy/streaming/http1_head.ex)
refuses bare-LF heads deliberately, and its moduledoc explains why: the
whole stack splits heads on `\r\n\r\n`, so an LF-only head would otherwise
never complete and the client would wait out the full head deadline for a
`400` it could have had immediately. RFC 9112 §2.2 only *permits* a
recipient to accept bare LF; it does not require it.

It is listed because it is a real interop difference — clients that three
other proxies serve get a `400` from us — and because the tag
`[alone-strict]` exists precisely so this does not get triaged as if it were
`[alone-lenient]`. Recorded, not to be fixed unless someone reports it.

---

## N2 — The forward door routes absolute-form by its authority {#n2}

**Case:** `ours/absolute-form-foreign` (`GET http://elsewhere.example/x` +
`Host: a`) — a tied pass on `http-garden-forward`. We dial
`elsewhere.example:80` (and `502` because it does not resolve), haproxy
`400`s, nginx and pound forward to `a`. RFC 9112 §3.2.2: a proxy MUST use
the request-target's authority and ignore `Host`. Ours is the correct
behaviour; recorded so the difference from the reverse door is not
mistaken for one.

## N3 — Where the two HTTP/1.1 suites disagree {#n3}

The point of running a normative suite next to a differential one is the
gap between them. Four cases sit in it, and in each the normative verdict
is the one to believe.

| case | garden said | probe says | reading |
|---|---|---|---|
| `Transfer-Encoding: ,chunked` ([F2](#f2)) | we are the odd one out | **Pass** — we answer `400` | The garden marked us different because two references forwarded it. RFC 9112 §6.1 says `400`. **F2's first half is a difference, not a defect.** |
| duplicate `Transfer-Encoding` ([F2](#f2)) | odd one out | **Pass** — `400` | Same. |
| bare-LF request heads ([N1](#n1)) | we refuse, all three references accept | **Warn** — RFC-May, either is allowed | Confirms N1 was correctly filed as "not a bug". |
| `HTTP/1.32` ([F5](#f5)) | forwarded verbatim, unlike the references | **Pass** on four of five version cases; only `HTTP/01.1` fails | F5 is narrower than the garden made it look. |

The traffic runs the other way too. Everything in
[F9](#f9), [F10](#f10) and [F11](#f11) is invisible to a differential
suite: `421`-vs-`400`, `502`-vs-`400` and a stray `100 Continue` are all
about the response, and the garden compares emitted *requests* only. No
amount of re-running it would have found them.

---

## N4 — `CONNECT` on the forward door is not a server method {#n4}

**Case:** `COMP-METHOD-CONNECT` (forward proxy port).

```
CONNECT example.com:443 HTTP/1.1
Host: example.com:443

  → HTTP/1.1 200 Connection established
```

Http11Probe tests **servers**, and RFC 9110 §9.3.6 says a server that
does not implement tunnelling should answer `400`, `405` or `501`. The
reverse listener does exactly that (`405`, and the case passes there).

On the forward proxy port, `CONNECT` is the port's whole purpose. `200
Connection established` is the correct answer, and the red cell is the
tool applying a server's expectations to a proxy. Recorded rather than
suppressed: if this case ever changes it means something real happened to
CONNECT handling.

---

## Still open from the other suites

Not from the garden, not triaged here, listed so this file is the one place
to start. Details in [CONFORMANCE_TESTING.md](CONFORMANCE_TESTING.md) and
[CONFORMANCE_HANDOFF.md](CONFORMANCE_HANDOFF.md).

* **`HPAX.Huffman.decode/1` raises a `FunctionClauseError`** on malformed
  HPACK and takes the per-connection `H2HolderCodec` loop down instead of
  answering `COMPRESSION_ERROR`. One connection, not the node — but it is an
  outright crash and it is client-reachable. The most consequential item on
  this page.
* **45 red h2spec cases**, still untriaged. The §8.1.x malformed-request
  hangs (17 cases that wait for a timeout instead of answering
  `RST_STREAM PROTOCOL_ERROR`) and the `generic/2` body stall look worst.
  All 45 are inside `H2HolderCodec`, and the forward door — measured on
  2026-08-23, once [F13](#f13) was fixed — reproduces every one of them
  exactly, plus the nine of [F15](#f15) that are its own.
* **Two testssl decisions, not defects:** the endpoint certificate is minted
  for 3650 days, and the reverse listener advertises `RSA+SHA1` among its
  TLS 1.2 signature algorithms while the secure ingress does not.
* **One Autobahn red** (`6.1.2`) attributed to the fixture, not the proxy.

## What the garden has not looked at yet

So the absence of findings below is not evidence of their absence:

* **The forward proxy's TLS leg and CONNECT-MITM inner requests.**
  `http-garden-forward` measures the plain forward port only; the secure
  ingress reaches the same forwarder but the identity there is a
  certificate, not an IP, so the relay would have to carry TLS
  ([HTTP_GARDEN_FORWARD_PLAN.md](HTTP_GARDEN_FORWARD_PLAN.md) §11).
* **Tab-prefixed first header lines** on the forward door. Measured by hand
  (`\tHost: a` is accepted as a header and the request is forwarded
  verbatim) but the corpus case `ours/tab-first-header` has no `Host` and
  is refused for that reason on both doors, so the suite cannot see it.
* **The H1→H2 bridge.** The garden's echo speaks H1, so nothing above
  exercises HPACK translation. h2spec owns that surface.
* **Responses.** The suite only compares emitted *requests*. See the F1
  scope note. `http11probe` scores the status line and connection state
  of the response, which is how [F9](#f9)–[F11](#f11) surfaced, but
  neither suite drives an **upstream that answers malformed** — what we
  forward to a client when the origin sends a bad chunked body, a bad
  status line or an impossible `Content-Length` is still unmeasured by
  anything.
