# Open proxy findings from conformance testing

Date: 2026-08-22. **Nothing here is fixed.** These are defects and
decisions the conformance suites surfaced, written down so they can be
worked on independently of the suites that found them.

Everything in §1 was measured on 2026-08-22 by the `http-garden-reverse`
differential suite against the plain reverse listener, across three runs
with an identical failing set. Each finding names the case(s) that prove
it, so a fix can be verified by re-running just those.

Facts marked **(inferred)** are reasoning from the code, not measurements —
they are the parts to check first, not to trust.

## How to reproduce any of this

```bash
./conformance/http_garden_prepare.sh
```

```bash
TEST_TENANT_ID=<system-test-tenant-uuid> ./conformance/run_conformance.sh http-garden-reverse --cases "ours/*chunk* trophy/03-cr-in-chunk-ext"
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
| [N1](#n1) | We refuse bare-LF request heads that every reference accepts | 1 | Not a bug |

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
* **Two testssl decisions, not defects:** the endpoint certificate is minted
  for 3650 days, and the reverse listener advertises `RSA+SHA1` among its
  TLS 1.2 signature algorithms while the secure ingress does not.
* **One Autobahn red** (`6.1.2`) attributed to the fixture, not the proxy.

## What the garden has not looked at yet

So the absence of findings below is not evidence of their absence:

* **The forward proxy on `:8888`.** Every finding above was measured on the
  reverse listener. F1, F2, F3 and F5 are in shared code and apply there
  too, but the forward path is additionally exposed: the strict
  `ReverseProxy.Ingress` parser does not run, so the lenient
  `H1PoolForwarder`/`Http1Head` grammar is the only one. Payloads that are
  refused at the reverse ingress today — colon-less field lines, `Header : v`,
  tab-prefixed first headers, `\x85` in a name — are forwarded verbatim on
  `:8888`. A `http-garden-forward` suite is planned
  ([HTTP_GARDEN_PLAN.md](HTTP_GARDEN_PLAN.md) §4 and §10).
* **The H1→H2 bridge.** The garden's echo speaks H1, so nothing above
  exercises HPACK translation. h2spec owns that surface.
* **Responses.** The suite only compares emitted *requests*. See the F1
  scope note.
