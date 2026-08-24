# Open proxy findings from conformance testing

Date: 2026-08-23. **Fixed so far: F1, F2, F3, F4, F5, F8, F9, F10, F11, F13,
F16, F17, F18 — everything else here is open. Every addressable HTTP/1.1
finding on the REVERSE door is now closed; what is left is the HTTP/2 codec
group (F19–F23) and the forward door's leniency (F7/F12).** These are defects
and decisions the conformance suites surfaced, written down so they can be
worked on independently of the suites that found them.

F12 and N4 were measured on 2026-08-23 by `http11probe-forward`. F13
was measured on 2026-08-23 by the `h2spec-forward` spike
([H2SPEC_FORWARD_PLAN.md](H2SPEC_FORWARD_PLAN.md) §2) and fixed the same
day; F14 and F15 are what the finished `h2spec-forward` suite measured
once it could run — the three HTTP/2 findings here, all on the forward
door. F16–F23 and N5 are the triage of the `h2spec-reverse` baseline's
45 red cases, done on 2026-08-23 by re-running the sections against the
live reverse listener and, where the report alone could not tell, with a
raw `:ssl` HTTP/2 client that prints every frame it gets back — they are
the first findings on the codec itself rather than on a front door.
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

**Continuing this work in a fresh session?** Start with
[CONFORMANCE_FIXES_HANDOFF.md](CONFORMANCE_FIXES_HANDOFF.md) — branch and
commit state, current baselines for all four suites, the decisions already
made (so they are not silently revisited), and the traps. The ranked table
below is the work queue.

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

For the codec findings (F16–F23), which need only docker and the TLS
reverse listener:

```bash
TEST_TENANT_ID=<system-test-tenant-uuid> ./conformance/run_conformance.sh h2spec-reverse --cases "generic/5 http2/8.1.2.3 http2/6.9.1 http2/6.3 http2/5.1"
```

The case detail in the report carries the raw bytes every proxy emitted,
which is the actual evidence. Reading guide and full baseline:
[CONFORMANCE_TESTING.md](CONFORMANCE_TESTING.md).

## Summary

| # | Finding | Cases | Severity |
|---|---|---|---|
| [F1](#f1) | Chunk-size lines: leading `+`/`-` and surrounding whitespace (including CR) accepted, then forwarded verbatim — **FIXED 2026-08-23** | 5 | was **High** |
| [F2](#f2) | `Transfer-Encoding: ,chunked` and duplicate `Transfer-Encoding` accepted, then forwarded verbatim — **FIXED 2026-08-23** | 2 | was **High** / Medium |
| [F3](#f3) | Bare CR forwarded inside header values — **FIXED 2026-08-23** (reverse door) | 1 | was Medium |
| [F4](#f4) | obs-fold continuation lines forwarded verbatim — **FIXED 2026-08-23** (reverse door) | 1 | was Low–Medium |
| [F5](#f5) | Unknown HTTP minor version — and asterisk-form with a non-OPTIONS method — forwarded verbatim — **FIXED 2026-08-23** | 4 | was Low |
| [F6](#f6) | `Connection` (and `Keep-Alive`) forwarded to the upstream | 0 — quirks only | Medium (spec) |
| [F7](#f7) | **Forward door:** field lines with no colon, a NUL, a high byte, or whitespace before the colon are accepted and forwarded verbatim; `Name : n` is read as `Name` and a missing body is waited for | 4 | **High** |
| [F8](#f8) | **Recording:** a non-UTF-8 header name made a whole insert batch retry forever — **FIXED 2026-08-22** | 1 | was High (operational) |
| [F9](#f9) | **We answer `421` where RFC 9112 requires `400`** — a missing, empty or malformed `Host` is not a misdirected request — **FIXED 2026-08-23** | 5 → 8 | was Medium |
| [F10](#f10) | **A client-side framing error is reported as `502 upstream unreachable`** — we blame the backend for bytes the client sent — **FIXED 2026-08-23** | 7 | was Medium |
| [F11](#f11) | **We send `100 Continue` to an HTTP/1.0 client** (RFC 9110 §10.1.1 MUST NOT) — **FIXED 2026-08-23** | 1 | was Low–Medium |
| [F12](#f12) | **Forward door:** oversized header names, values, methods and header COUNTS are forwarded, where the reverse listener refuses | 3 → 5 | Medium |
| [F13](#f13) | **Forward door, HTTP/2:** the client's SETTINGS was not ACKed until the first HEADERS arrived — a client that completes the handshake first hung (RFC 9113 §6.5.3 MUST) — **FIXED 2026-08-23** | 43 of 44 `generic` (timeout) | was Medium |
| [F14](#f14) | **Forward door, HTTP/2:** an `http://` upstream is dialled with **h2c prior knowledge**, so an HTTP/1.1-only origin gets `502` — the reverse door bridges the same shape | preflight; whole suite | Medium |
| [F15](#f15) | **Forward door, HTTP/2:** the HEADERS peek loop ACKs SETTINGS without validating any parameter, and ignores the connection-level frames it does not need — **SETTINGS half fixed 2026-08-23** (by `4d0d550f`, not by this work) | 9 → 4 | was Medium, now Low |
| [F16](#f16) | **H2 codec:** a malformed request is refused with `RST_STREAM(INTERNAL_ERROR)` where RFC 9113 says `PROTOCOL_ERROR` — the validator is right, the error code is wrong — **FIXED 2026-08-23** | 8 | was Low (one mapping) |
| [F17](#f17) | **H2 codec:** an HPACK static-table entry with an empty value decodes as `nil` and crashes the bridge translator — **FIXED 2026-08-23** | 1 | was Medium |
| [F18](#f18) | **H2 codec:** malformed Huffman in a header block raises inside `HPAX` and tears the connection down instead of `GOAWAY(COMPRESSION_ERROR)` — **FIXED 2026-08-23** | 0 — hidden by the close | was Medium |
| [F19](#f19) | **H2 codec:** the send window is all-or-nothing — a window smaller than the next chunk sends nothing | 5 | Medium |
| [F20](#f20) | **H2 codec:** PRIORITY frames are discarded before any validation (stream 0, bad length, self-dependency) | 4 | Low |
| [F21](#f21) | **H2 codec:** frame types the parser skips bypass the CONTINUATION interleave check | 3 | Low–Medium |
| [F22](#f22) | **H2 codec:** request-header validation gaps (unknown/response pseudo-headers, pseudo in trailers or after a regular field, `connection`/`te`, uppercase names, missing `:scheme`, trailers without END_STREAM) — and the direct H2→H2 path runs no validator at all | 9 | Medium |
| [F23](#f23) | **H2 codec:** no stream-state enforcement — frames on idle, half-closed and closed streams are silently dropped or served | 14 | Medium |
| [N1](#n1) | We refuse bare-LF request heads that every reference accepts | 1 | Not a bug |
| [N2](#n2) | The forward door routes absolute-form by its authority and ignores `Host` | 1 | Not a bug |
| [N3](#n3) | Four cases where the normative suite and the differential suite disagree — and the normative one is right | 4 | Not a bug |
| [N4](#n4) | The forward door answers `CONNECT` with `200 Connection established`, which a server-tester scores as a failure | 1 | Not a bug |
| [N5](#n5) | `SETTINGS_MAX_CONCURRENT_STREAMS` is advertised but not enforced per connection — a deliberate revert, not an oversight | 1 | Decision (open) |
| [N6](#n6) | We refuse a trailing space in a chunk-size line where all three references forward it — alone in the strictest SAFE option | 1 | Not a bug |

### Fix candidates, ranked

Cases-fixed per change, across all suites, from the run that measured each
on 2026-08-23 (`h2spec-reverse` was 101/45/1 then, `http11probe-reverse` 121/38/54,
`http-garden-reverse` 42/11; the forward variants add F7/F12/F15 on top).
Tick them off here as they land. `h2spec-reverse` is now **110/36/1** — candidates
1–3 are struck through below and the nine cases they moved are already out
of the counts in the rest of the table.

| # | Change | Findings | Cases | Effort |
|---|---|---|---|---|
| ~~1~~ | ~~Map `{:malformed_request, _}` / `{:content_length_overflow, …}` to `PROTOCOL_ERROR` in `h2_internal_error_for/1`~~ **DONE 2026-08-23** | F16 | 8 h2spec | three clauses |
| ~~2~~ | ~~Normalise `nil` header values to `""` in `H2HpackCodecPair.decode/2`~~ **DONE 2026-08-23** | F17 | 1 h2spec | one line |
| ~~3~~ | ~~Rescue the `HPAX` raise in the same function → `GOAWAY(COMPRESSION_ERROR)`~~ **DONE 2026-08-23** | F18 | 0 (crash) | small |
| ~~4~~ | ~~Answer a missing, empty or malformed `Host` with `400` in `Ingress.route_by_host/3`; `431` → `400` for an oversized method~~ **DONE 2026-08-23** | F9 | 8 probe | one guard |
| ~~5~~ | ~~`chunk-size = 1*HEXDIG` + a real chunk-ext grammar in `H1ChunkedDecoder.parse_chunk_size/1`~~ **DONE 2026-08-23** | F1 | 5 garden + 13 probe | one function |
| ~~6~~ | ~~`Content-Length` is `1*DIGIT`: no sign (`+5`, `-0`)~~ **DONE 2026-08-23** | with F1 | 2 probe | one guard |
| 7 | Clamp a DATA chunk to the available send window instead of refusing it | F19 | 5 h2spec | small, `H2FlowControl` |
| 8 | Decode PRIORITY far enough to validate it | F20 | 4 h2spec | parser only |
| 9 | Run the CONTINUATION interleave check on skipped frames too | F21 | 3 h2spec | parser only |
| ~~10~~ | ~~Answer a client framing error with `400`, never `502`~~ **DONE 2026-08-23** | F10 | 8 probe + 2 hangs | fell out of #5, plus a reason tag |
| 11 | Idle-stream frames → `GOAWAY(PROTOCOL_ERROR)` (sid above the highest, even sid, lower sid) | F23 (idle half) | 6 h2spec | small |
| ~~12~~ | ~~Do not forward `100 Continue` to an HTTP/1.0 client~~ **DONE 2026-08-23** | F11 | 1 probe | one guard |
| 13 | Drop `RSA+SHA1` from the reverse listener's TLS 1.2 signature algorithms | testssl-reverse | 1 | one option |
| ~~14~~ | ~~Forward-door request-head validation parity with the reverse ingress~~ **DONE 2026-08-23** | F7, F12 | 26 probe + 7 garden | shared the validator |
| 15 | Extend `HeaderTranslator.validate_request_pseudo/1` and run it on the direct H2→H2 path | F22 | 9 h2spec | medium |
| ~~16~~ | ~~Refuse bare CR, obs-fold, control/NUL bytes in field values, non-ASCII request targets~~ **DONE 2026-08-23** (reverse door only) | F3, F4 | 7 probe + 2 garden | one guard |
| 17 | Half-closed / closed stream tracking | F23 (rest) | 8 h2spec | medium — see F23 |
| 18 | ~~Validate settings in the peek loop~~ (done in `4d0d550f`), or start the codec at byte 0 to close the remaining four | F15 | 4 h2spec-forward | plan §3.2-B |
| ~~19~~ | ~~`Transfer-Encoding` list parsing~~ **DONE 2026-08-23** | F2 | 2 garden | small |
| ~~20~~ | ~~Version and request-target syntax (`HTTP/1.32`, `HTTP/01.01`, `GET *`)~~ **DONE 2026-08-23** | F5 | 3 probe + 1 garden | small |

Not candidates: N1–N5, the testssl `cert_extlifeSpan` / `HSTS` / `BREACH`
/ `FS_KEMs` / `cert_revocation` findings (decision, fixture, fixture,
scanner artifact, fixture) and Autobahn `6.1.2` (fixture).

**On severity.** None of these is an exploit on its own. Each is a *desync
primitive*: it only matters when the next hop reads the same bytes
differently than we do. (The largest one, [F1](#f1), is fixed: the
chunk-size grammar was the single function behind five garden cases and
thirteen probe cases.) That is also exactly why they are worth fixing — a
proxy's job is to make sure that cannot happen, and the whole class of
request-smuggling attacks lives in the gap.

They share one shape, which is worth naming once: **we accept something
lenient, and then forward the original bytes unchanged.** Either half alone
would be safe. Accepting leniently and re-emitting canonically would be
safe. Refusing would be safe. Accepting and forwarding verbatim hands the
disagreement to the backend.

---

## F1 — Chunk-size line parsing is too lenient — FIXED {#f1}

**Fixed 2026-08-23.** `H1ChunkedDecoder.parse_chunk_size/1` validates the hex
run directly (`1*HEXDIG`, no sign, no padding) instead of normalising first,
and refuses a control character inside a chunk extension. Measured on
`http11probe-reverse`: **16 cases fixed, 0 new** (121/38/54 → 137/22/54),
which is F1, F10 and candidate #6 together — see each section for its share.
On `http-garden-reverse`: **all 5 fixed** (42/11 → 46/7), with one new
failure that is [N6](#n6), not a regression.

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
(`trophy/13`) are all correctly refused today. A trailing space (`5 `) was
accepted by us *and* by all three references, so it was not a differential and
the original note called tightening it optional. It is tightened anyway: the
normative suite disagrees with the references here and the normative suite is
right (`SMUG-CHUNK-SIZE-TRAILING-OWS` is in the fixed set), which is the same
shape as [N3](#n3).

**The fix.** A `hexdigits_only?/1` walk over the size, with the split on `;`
kept so an extension is still allowed:

```elixir
defp parse_chunk_size(line) do
  case :binary.split(line, ";") do
    [size] -> parse_hex_size(size)
    [size, ext] -> with {:ok, n} <- parse_hex_size(size),
                        :ok <- validate_chunk_ext(ext),
                        do: {:ok, n}
  end
end
```

**The chunk-ext grammar is deliberately NOT parsed in full.** Nothing
downstream reads extensions, and a strict token/quoted-string parser would
refuse real-world clients for no gain. What is refused is the part that
creates a differential — a control character (bare CR, LF, NUL, DEL) inside
the extension, which a stricter or sloppier hop may treat as ending the line
somewhere else than we do. That decision leaves exactly two probe cases red
on purpose: `SMUG-CHUNK-BARE-SEMICOLON` and `SMUG-CHUNK-EXT-INVALID-TOKEN`.
Both are extension *syntax*, neither moves the chunk boundary. Closing them
means writing the full grammar; the trade is written down here rather than
left as an unexplained red.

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

All five went green (run `c156f90f`). `ours/trailing-space-chunk-size` turned
red in the same run — that is [N6](#n6), and it is the most instructive case
in the file.

---

## F2 — `Transfer-Encoding` list parsing and duplicates — FIXED {#f2}

**Fixed 2026-08-23.** The coding list is parsed in full by
[`H1Grammar.transfer_codings/1`](../lib/reactive_proxy/proxy/streaming/h1_grammar.ex),
and a duplicate `Transfer-Encoding` header joins the duplicate-`Content-Length`
rule in `validate_request_head_framing/2`. Both refuse with `400 + close`.
Measured on `http-garden-reverse`: **both cases fixed, 0 new**.

Unlike F3/F4/F5 this is at BOTH doors. It is a framing rule, not a field-syntax
rule: the neighbouring TE+CL and duplicate-`Content-Length` rejections have
always applied to the forward proxy too, and `TE: TE` is the classic smuggling
primitive — the one place where being a transparent pipe is the dangerous
answer regardless of which port the request arrived on.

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

## F3 — Bare CR forwarded inside header values — FIXED {#f3}

**Fixed 2026-08-23, at the reverse door only.**
`Ingress.validate_request_syntax/2` refuses a field name that is not a token
and a field value carrying any C0 control or DEL (HTAB excepted). Measured on
`http11probe-reverse`: **7 cases fixed, 0 new** (145/14/54 → 152/7/54),
covering F3, F4 and the request-target cases with one guard —
`malformed-input` is now a clean sweep. On `http-garden-reverse`: **2 fixed,
0 new** (46/7 → 48/5), which is this finding and [F4](#f4).

**The tension below is resolved by SCOPE, and it is worth stating plainly
because the finding asked for a deliberate decision rather than a patch.**
The reverse listener is an origin's front door facing internet clients, and
every reference proxy answers `400` there; refusing costs nothing a real
client wanted. The FORWARD proxy is an interception and debugging tool whose
entire value is showing exactly what a client sent — refusing there would
break the thing it exists to do. So the forward door is deliberately
untouched, and its leniency remains its own open finding
([F7](#f7)/[F12](#f12), candidate #14) to be decided on its own terms.

Note the design doc the tension cites,
[BYTE_FAITHFUL_FORWARDING.md](BYTE_FAITHFUL_FORWARDING.md), is **stale** —
it describes an opt-in per-tenant path and a `forwarding_mode` column that
features 023/024 removed. The substance still held (the H1 path does forward
header bytes verbatim), but the document should not be read as current.

**A recording bug went with it.** The doc's own blast-radius note recorded
"three `logs/error.log` lines per run, all `[ExchangeBuffer] QUARANTINED
poison row`" — a NUL and an overlong-UTF-8 sequence in forwarded headers that
Postgres text cannot hold, so those exchanges were **not recorded at all**.
Measured across the two runs either side of this fix: **3 poison rows before,
0 after.** A smuggling-shaped request is exactly the one you want in the log.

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

**Tension to resolve, not just a patch** *(recorded as originally written;
resolved by scope — see the banner above).* Rejecting CR conflicts with the
verbatim-forwarding design that the whole H1 path is built around. The two
honest options are to refuse the request at parse time (what haproxy and
nginx do) or to keep forwarding and accept that we are a transparent pipe for
an injection primitive. This is a decision, and it should be made
deliberately rather than by adding a guard where one happens to fit.

---

## F4 — obs-fold continuation lines forwarded verbatim — FIXED {#f4}

**Fixed 2026-08-23** by the same guard as [F3](#f3), and by a pleasing
accident: `Http1RequestParser` hands a folded value back with its CRLF still
embedded (`"1\r\n 2"`), so an obs-fold fails the field-value control-character
check without needing a rule of its own. RFC 9112 §5.2 allows reject or
replace-with-SP; this rejects.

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

**The fix.** Refuse — see above. The note that our *parsed* view already
disagreed with the bytes we forwarded is what made "keep forwarding"
indefensible: the proxy's own understanding of the request and the request it
handed on were two different messages.

---

## F5 — Request-line syntax forwarded verbatim — FIXED {#f5}

**Fixed 2026-08-23,** reverse door only (the F3 scope decision). The version
guard reads the RAW request line — `:erlang.decode_packet` hands `HTTP/01.01`
and `HTTP/1.1` back as the same `{1, 1}` tuple, so the parsed view cannot tell
them apart at all. A malformed version is `400`; a well-formed one whose MAJOR
is not 1 is `505`, which is what it means. Asterisk-form with a non-OPTIONS
method is `400`. Measured on `http11probe-reverse`: **4 cases fixed, 0 new**
(152/7/54 → 156/3/54, strict 132 → 136) — the fourth is [F11](#f11), fixed in
the same pass.

One case MOVED rather than being fixed: `MAL-H2-PREFACE` (`PRI * HTTP/2.0`) was
answered `400` and is now `505`. It passes either way — and 505 is the better
answer, since the preface is a well-formed request line naming a version this
listener does not speak (RFC 9113 §3.2), not a malformed head.

**Cases:** `ours/version-1-32` (`alone`), `COMP-VERSION-LEADING-ZEROS`,
`RFC9112-2.3-INVALID-VERSION`, `COMP-ASTERISK-WITH-GET`.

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

## F7 — The forward door forwards malformed field lines verbatim — FIXED {#f7}

**Fixed 2026-08-23.** `Http1Head.invalid_field_line?/1` runs in
`H1PoolForwarder.parse_request_head/2`, which is the head-assembly point both
doors share — candidate #14's "share the validator", done at the one place
where sharing is automatic. Measured together with F5's request-line guard,
F9's Host guard and F12: `http11probe-forward` **116/43/54 → 155/4/54** (39
cases, zero new failures) and `http-garden-forward` **38/15 → 51/2**. The
reverse suites did not move (`http11probe-reverse` 156/3 unchanged).

**It reads the RAW line, and that is the whole trick.**
`Http1Head.parse_header_lines/1` runs `String.trim/1` on the name, so
`Content-Length : 34` is already `content-length` by the time anything looks
— the third time in this arc that validating the parsed view instead of the
bytes would have missed the case entirely (after `strip_port/1` in F9 and
`String.trim/1` in F2).

**This NARROWS the F3 scope decision — deliberately, and only this far.** F3
said the forward proxy stays lenient because its value is showing exactly
what a client sent. That still holds for everything we can represent: obs-text
in values, unusual-but-parseable requests, anything an origin might dislike
all go through untouched, and the "legal bytes" test pins them. It does not
hold for these three shapes, because for these the forward door was **not**
showing what the client sent:

  * a colon-less line was dropped from the parsed view and present on the
    wire, so we recorded one request and forwarded a different one — an
    interception proxy failing at the one job it exists for;
  * a NUL or high byte in the head made the exchange a poison row, so it was
    never recorded at all (the same loss F8 fixed);
  * `Name : v` was read as a length here and as junk one hop later.

Refusing loudly, with the offending bytes in the log, shows an operator
strictly more than silently forwarding did. What is genuinely lost is using
the proxy to probe an origin with deliberately malformed headers; if that
turns out to matter, this is one predicate to gate.

**Cases:** `trophy/14-colon-less-line`, `trophy/20-nul-header-line`,
`trophy/06-high-byte-header-name`, `ours/space-before-colon`, and — since the
F3/F4 fix — `ours/obs-fold` and `trophy/10-cr-in-value`: six on
`http-garden-forward`, all green on `http-garden-reverse` (refused `400` by
`ReverseProxy.Ingress`). Every reference answers `400` to the first three;
pound forwards the fourth. Normatively the same finding is 26 of the 29
`http11probe-forward` failures, every one of them tagged
`differs-from-reverse`.

**The forward door has no other open finding.** As of the 2026-08-23 runs
(`http11probe-forward` 130/29/54, `http-garden-forward` 44/9), every failure
on this door is either this finding's family (F7/F12, plus F5's
`ours/version-1-32`) or one of the three deliberate ones the reverse door
also carries. The gap is exactly the scope decision, and it widens with every
reverse-door fix — which is the number to weigh when deciding whether to
close it.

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

## F9 — `421` where RFC 9112 requires `400` — FIXED {#f9}

**Fixed 2026-08-23.** A `valid_host_field?/1` guard in
[`Ingress.route_by_host/3`](../lib/reactive_proxy/reverse_proxy/ingress.ex)
runs before `SiteCache.match/1`; `421` now means only what it should — a
well-formed authority naming a site we do not serve. Measured on
`http11probe-reverse`: **8 cases fixed, 0 new** (137/22/54 → 145/14/54).

Three of those eight were not in the original list, and each is worth a line
because the write-up did not predict them:

  * `COMP-HOST-WITH-PATH` (`Host: probe:8080/path`) was **forwarded with a
    200**, not answered 421. `strip_port/1` splits at the first `:`, so the
    path was already gone by the time anything looked at the value — the
    guard therefore validates the RAW field value, before the port strip.
  * `SMUG-MULTIPLE-HOST-COMMA` (`Host: a, b`) came free: a comma is how a
    multi-Host request survives a hop that folds duplicate fields into one
    value, and `duplicate_host?/1` only ever caught *separate* headers.
  * `MAL-LONG-METHOD` needed its own change — see below.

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

**Severity: was Medium.** No desync — every one of these was refused, which
is the safe direction. It was a wrong status code on the reject path, worth
fixing because `421` invites a client retry that cannot succeed. The
exception was `COMP-HOST-WITH-PATH`, which was not refused at all.

**Adjacent, same shape — also fixed:** `MAL-LONG-METHOD` was answered `431
Request Header Fields Too Large`. That came from the head-size cap in
`do_read_head/5`, which cannot tell "the field section is enormous" from "we
are still reading the request line". It can now: if the buffer holds no CRLF
yet there are no header fields, so an oversized request LINE is `400` and the
field-section cap keeps its `431`. Both halves are pinned by a test.

---

## F10 — A client framing error is reported as `502 upstream unreachable` — FIXED {#f10}

**Fixed 2026-08-23**, both halves.

  1. The request is now refused — that is [F1](#f1).
  2. The status is now `400`, and the body no longer names the upstream.

The second half needed more than a status swap, because the SAME
`H1ChunkedDecoder` reasons arise reading the upstream's RESPONSE body, where
they genuinely are a 502. The request-body pump therefore tags its errors —
`classify_request_body_error/1` wraps them as `{:client_framing, reason}` —
and `request_failure_status/1` + `request_failure_body/2` read that tag at
both the recording site and `run_transaction`'s wire site, which had to stay
in agreement. An untagged reason is by construction not client-caused.

Worth knowing for anyone reading the original measurement: the **prebuffer**
path (body inspection on) already answered `400` here — it reads the whole
body before any upstream contact and has its own error branch. Only the
**streaming** pump, which is what a tenant with no body matchers uses, blamed
the upstream. The regression test pins `body_inspection_required: false` for
exactly that reason; without it the test passes against the unfixed code.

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

**Severity: was Medium.** Safe direction — the request does not reach the
origin intact — but it made a client-side defect look like an infrastructure
incident, which is how real outages get misdiagnosed.

---

## F11 — `100 Continue` sent to an HTTP/1.0 client — FIXED {#f11}

**Fixed 2026-08-23.** `maybe_handle_100_continue/2` consults `parsed.version`
and skips the interim for an HTTP/1.0 client. The `Expect` header is still
stripped either way — RFC 9110 says to IGNORE the expectation, so the upstream
must not be asked to answer one we declined to negotiate. Both doors, since the
desync is in the response stream we write to the client. Measured on
`http11probe-reverse` as part of the F5 run: **1 case fixed, 0 new**.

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

## F12 — The head-size limits were measured on the wrong side of a branch — FIXED {#f12}

**Fixed 2026-08-23, and the mechanism turned out to be worse than the
write-up below.** This was filed as "the forward door has no limits". It has
them — `:max_header_count` (100) and `:max_header_size_bytes` (8192), plus a
64 KB head cap — and they were simply **never enforced on a head that had
arrived**:

  * `HttpProxyServer.peek_request_headers/1` measured the limits, but it only
    ever sees a head that is complete in the FIRST read; otherwise it answers
    `:incomplete`, IP auth resolves, and dispatch proceeds with the head
    never measured.
  * Both read loops (`H1PoolForwarder.do_read_request_head/2` and
    `Ingress.do_read_head/5`) checked their byte cap inside the "keep
    reading" branch — the one that runs while the head is still arriving.

So **writing the request head in two packets was enough to walk a
10,000-header request past a limit the operator had configured**, at either
door. Verified directly against the running proxy: one `send` → `431`, the
same bytes split across two `send`s with a 50 ms gap → `200` from the origin.
That is not a missing limit, it is a limit that does not hold, which is worse
— an operator reading `config/config.exs` has every reason to think they are
protected.

The fix measures the assembled head, at both doors:
`Http1Head.validate_head_limits/2` is called from
`H1PoolForwarder.parse_request_head/2`, the byte cap moved out of the
"keep reading" branch, and the peek now calls the same shared function so the
two cannot drift. An oversized request LINE still answers `400` rather than
`431` (F9's rule: "header fields too large" cannot be honest before any field
has been read).

Cases fixed: `MAL-LONG-HEADER-NAME`, `MAL-LONG-HEADER-VALUE`,
`MAL-LONG-METHOD`, `MAL-MANY-HEADERS`, `MAL-LONG-URL`.

The original write-up follows, for the record.

**Cases:** `MAL-LONG-HEADER-NAME`, `MAL-LONG-HEADER-VALUE`,
`MAL-LONG-METHOD`, `MAL-MANY-HEADERS` (forward proxy port; measured
2026-08-23 by `http11probe-forward`).

**Grew by two after F9, without anyone touching the forward door.** The
2026-08-23 19:04 run reported `MAL-LONG-METHOD` and `MAL-MANY-HEADERS` as NEW
failures, and neither is a regression: both are `differs-from-reverse`, and
what changed is the other side of that comparison. F9 made the reverse
listener answer `400` to an oversized request line, and the reverse header cap
already answered `431` to 10,000 header fields — so a gap that was always
there became visible the moment the reverse door stopped forwarding too. Every
reverse-door fix widens this finding the same way. That is the cost of the F3
scope decision, and it should be counted honestly when F7/F12 is next
weighed.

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
`h2spec-reverse` suite passes 101 cases while the forward door passes one.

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

## F15 — The HEADERS peek loop ACKs SETTINGS blind and ignores the rest — HALF FIXED {#f15}

**Half fixed 2026-08-23, and not by this work.** `4d0d550f` ("Fix recording
data loss, H2 peek ACKs and WS pmd recording") calls
`H2FrameRouter.validate_settings/1` in the peek loop, so the five ACK-shaped
cases below (`http2/6.5.2/1–4`, `http2/6.9.2/3`) now answer `GOAWAY` on both
doors. That commit is an ancestor of `main` but not of the sha the nine-case
baseline ran at, so the first `h2spec-forward` measurement simply predates
it. **Four cases remain**, all of them the "ignores the frame, waits out the
timeout" half: `http2/6.9/1`, `6.9.1/2`, `8.2/1`, `3.5/2`. Re-measured
2026-08-23: forward 147 / 106 / 40 / 1, four differing from reverse.

**Cases:** nine when this was written, all differing from the reverse
listener in the `h2spec-forward` baseline of 2026-08-23 — the first five
struck through below are the ones `4d0d550f` closed:

| case | what it sends | reverse | forward |
|---|---|---|---|
| ~~`http2/6.5.2/1`~~ | `SETTINGS_ENABLE_PUSH` other than 0 or 1 | `GOAWAY(PROTOCOL_ERROR)` | ~~ACK~~ fixed |
| ~~`http2/6.5.2/2`~~ | `SETTINGS_INITIAL_WINDOW_SIZE` above the maximum | `GOAWAY(FLOW_CONTROL_ERROR)` | ~~ACK~~ fixed |
| ~~`http2/6.5.2/3–4`~~ | `SETTINGS_MAX_FRAME_SIZE` below the initial / above the maximum | `GOAWAY(PROTOCOL_ERROR)` | ~~ACK~~ fixed |
| ~~`http2/6.9.2/3`~~ | `SETTINGS_INITIAL_WINDOW_SIZE` overflowing an existing window | `GOAWAY(FLOW_CONTROL_ERROR)` | ~~ACK~~ fixed |
| `http2/6.9/1`, `6.9.1/2` | `WINDOW_UPDATE` overflowing the flow-control window | `GOAWAY` | timeout |
| `http2/8.2/1` | a client-sent `PUSH_PROMISE` | `GOAWAY(PROTOCOL_ERROR)` | timeout |
| `http2/3.5/2` | an invalid connection preface | `GOAWAY(PROTOCOL_ERROR)`, then close | close, no GOAWAY |

All nine send their trigger frame **before the first HEADERS**, so all nine
are answered by `Http2Handler`'s peek loop
(`do_read_until_first_headers/6`) rather than by `H2HolderCodec`. The peek
exists only to find `:authority` before the codec — which is 1:1 with an
upstream — can be started, and it is a second, minimal H2 endpoint: since
the F13 fix it answers PING and SETTINGS in wire order, and that is all.
`validate_settings/1` used to live only in the codec, which has not been
started yet, so the ACK went out without a single parameter being looked
at; `4d0d550f` moved that check into the peek and closed those five. What
remains: every other connection-level frame is passed through the router
and ignored, and the case waits out its timeout.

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

**Severity: was Medium, now Low.** No desync and no crash: every one of
these is a connection the peer opened in order to be told it was wrong. The
sharp half was the five ACKs for settings we never applied — a lie on the
wire — and those are gone. What is left is four frames we ignore, on the
main proxy port's HTTP/2 entry for all three transports (plain h2c, h2c in
the TLS leg, CONNECT-MITM inner H2).

---

## F16 — A malformed request is refused with `INTERNAL_ERROR`, not `PROTOCOL_ERROR` — FIXED {#f16}

**Fixed 2026-08-23.** Three clauses in `h2_internal_error_for/1`
([h2_holder_codec.ex](../lib/reactive_proxy/proxy/streaming/h2_holder_codec.ex))
map `{:malformed_request, _}`, `{:content_length_overflow, _, _}` and
`{:content_length_underflow, _, _}` to `PROTOCOL_ERROR`. All eight cases are
green — and now answer in 2–6 ms instead of scoring as h2spec's 3 s timeout.
Regression tests: `test/reactive_proxy/proxy/streaming/h2_holder_codec_protocol_error_test.exs`.

**Cases:** `http2/8.1.2.3/1` (empty `:path`), `/2` (no `:method`), `/4`
(no `:path`), `/5`, `/6`, `/7` (duplicated `:method` / `:scheme` /
`:path`), `http2/8.1.2.6/1` and `/2` (`content-length` that does not
match the DATA received). Eight of the forty-five.

All eight are reported as **"got Timeout"**, which is misleading: the
codec answers every one of them within a millisecond. Measured with the
raw client against the live reverse listener:

```
client → HEADERS (:scheme :path :authority — no :method) END_STREAM
server → SETTINGS  WINDOW_UPDATE  SETTINGS+ACK  RST_STREAM(sid=1, code=2)
```

Code 2 is `INTERNAL_ERROR`. h2spec's `VerifyStreamError` keeps reading
after a RST_STREAM with the wrong code until its 3 s timeout, so the
report shows the timeout, not the frame. The server log shows the real
sequence: `[H2ToH1Translator] exchange failed …
{:malformed_request, :missing_pseudo_header}` followed by
`[H2HolderCodec] bridge exchange failed sid=1`.

**Where.** [`HeaderTranslator.validate_request_pseudo/1`](../lib/reactive_proxy/proxy/streaming/bridge/header_translator.ex#L66)
already rejects all eight shapes (required pseudo-headers, duplicates,
a `:path` that is not origin-form), and the translator's request-body
framing catches the content-length mismatch
(`{:content_length_overflow, declared, sent}`). The refusal reaches the
codec as `{:exchange_failed, reason}` and is mapped by
[`h2_internal_error_for/1`](../lib/reactive_proxy/proxy/streaming/h2_holder_codec.ex#L3701),
which knows `:no_capacity` / `:goaway` / `:pool_full` and sends
`INTERNAL_ERROR` for everything else.

RFC 9113 §8.1.1: "Malformed requests or responses that are detected MUST
be treated as a stream error of type PROTOCOL_ERROR." `INTERNAL_ERROR` tells
the client *we* failed; a retry is reasonable and will fail the same way.

**The fix.** Three clauses:

```elixir
defp h2_internal_error_for({:malformed_request, _}), do: @h2_protocol_error
defp h2_internal_error_for({:content_length_overflow, _, _}), do: @h2_protocol_error
defp h2_internal_error_for({:content_length_underflow, _, _}), do: @h2_protocol_error
```

(the underflow is what the same framing path produces when END_STREAM arrives
short). The direct H2→H2 path never produces these reasons today — see
[F22](#f22).

**Severity: was Low.** Wrong error code on a stream we correctly refuse. It was
first on the list because it is eight cases for three lines.

**Verify with:**

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh h2spec-reverse --cases "http2/8.1.2.3 http2/8.1.2.6"
```

`http2/8.1.2.3/3` (missing `:scheme`) stays red — that one is F22. Measured
after the fix: 26/27 on `generic/5 hpack/5.2 http2/8.1.2.3 http2/8.1.2.6`,
`8.1.2.3/3` the only remaining failure.

---

## F17 — An HPACK static-table entry with an empty value decodes as `nil` and crashes the translator — FIXED {#f17}

**Fixed 2026-08-23.** `H2HpackCodecPair.decode/2` normalises a `nil` value to
`""` before returning (fast-pathed when every value is already a binary, so the
common case does not rebuild the list). `generic/5` is 15/15.

**Case:** `generic/5/1` ("Sends a indexed header field representation").
The report says "expected HEADERS Frame … got RST_STREAM Frame", and the
log for the same second says `{:translator_crash, "errors were found at
the given arguments: 1st argument: not an iodata term"}`.

h2spec sends its usual request headers and appends the single byte
`0xba` — an indexed representation of static-table entry 58, which is
`user-agent` with an empty value. `HPAX` decodes it as
`{"user-agent", nil}`, not `{"user-agent", ""}`:

```elixir
iex> HPAX.decode(<<0x82, 0xba, 0x81>>, HPAX.new(4096))
{:ok, [{":method", "GET"}, {"user-agent", nil}, {":authority", nil}], _}
```

The same is true of index 1, `:authority`. The H2→H1 translator builds the
H1 head as iodata and raises on the `nil`; the `try/rescue` around the
exchange turns that into `{:exchange_failed, {:translator_crash, _}}` and
the stream is refused with `INTERNAL_ERROR`. A request that sends
`user-agent: ""` as a literal (`{"user-agent", ""}`) is served normally —
measured both ways — so it is only the indexed form.

Nothing forbids a client from doing this; any HPACK encoder that finds a
static-table match for name *and* value may use the indexed form, and
`:authority` with an empty value is exactly what a client sends when it
has no authority to give.

**Where.** [`H2HpackCodecPair.decode/2`](../lib/reactive_proxy/proxy/streaming/h2_hpack_codec_pair.ex#L37)
returns `HPAX`'s list as-is. The encode side of the same module already
coerces non-binary values because `HPAX.encode/3` raises on them — the
decode side has the mirror-image gap.

**The fix.** Normalise in `decode/2`, so every consumer (rules, recording, the
holder's re-encode, the bridge) sees what the wire meant. The encode side
already coerced non-binary values for the mirror-image reason.

**Severity: was Medium.** Client-reachable, one stream per occurrence, and
the failure is attributed to us. Not a desync.

**Verify with:** `--cases "generic/5"`.

---

## F18 — Malformed Huffman raises inside `HPAX` and tears the connection down — FIXED {#f18}

**Fixed 2026-08-23.** `H2HpackCodecPair.decode/2` now has a `rescue`/`catch`
returning `{:error, {:compression_error, detail}}`, and every HPACK-decode
error branch in `H2HolderCodec` and `H2ConnectionHolder` sends
`GOAWAY(COMPRESSION_ERROR, 0x9)` instead of `PROTOCOL_ERROR` (RFC 9113 §4.3).
The three `hpack/5.2` cases still pass — now honestly. Unit tests feed the
three h2spec byte strings through the pair, since the suite cannot tell the
difference.

**Cases:** none red — `hpack/5.2/1`, `/2`, `/3` (padding longer than 7
bits, padding not all ones, the EOS symbol) all **pass**, because a closed
connection satisfies "GOAWAY(COMPRESSION_ERROR) / Connection closed". The
pass is the crash.

```elixir
iex> HPAX.decode(<<0x40, 0x01, 0x61, 0x83, 0xFF, 0xFF, 0xFF>>, HPAX.new(4096))
** (FunctionClauseError) no function clause matching in HPAX.Huffman.decode/…
```

`HPAX` returns `{:error, _}` for a bad index or a table-size update over
the limit (those three cases pass honestly) but **raises** on bad Huffman.
`H2HpackCodecPair.decode/2` has no rescue; the codec's `step/1` catches
the exception, logs it at `[error]` with a stacktrace, and closes the
connection — every multiplexed stream on it, not just the bad one, and
with no GOAWAY.

**One correction to the measurement above.** Only two of the three shapes
actually raise. `HPAX` detects "padding not all ones" itself and returns
`{:error, {:protocol_error, :invalid_huffman_encoding}}` — which, being an
HPACK decoding error, is now also a `COMPRESSION_ERROR` at the callers. The
over-long padding and the explicit EOS symbol are the two that raised.

**Severity: was Medium.** Client-reachable crash of a shared connection. Listed
in "Still open" since 2026-08-22; now it has a number.

---

## F19 — The send window is all-or-nothing, so a partial window sends nothing {#f19}

**Cases:** `generic/2/2`, `generic/2/3`, `http2/6.5.3/1`,
`http2/6.9.1/1`, `http2/6.9.2/1`. All five set
`SETTINGS_INITIAL_WINDOW_SIZE` to 1 (or shrink it to 1 mid-stream), send
a request whose response body is 2 bytes, and expect a 1-byte DATA frame.
All five report "expected DATA Frame (length:1) … got HEADERS Frame
(length:89)": we send the response HEADERS and then nothing, and the case
times out waiting for the single byte the window allows.

**Where.** [`try_send_data_chunks/4`](../lib/reactive_proxy/proxy/streaming/h2_holder_codec.ex#L4817)
sizes each chunk as `min(byte_size(bytes), max_frame_size)` and asks
`H2FlowControl.consume_send/3` for exactly that many bytes;
[`consume_send/3`](../lib/reactive_proxy/proxy/streaming/h2_flow_control.ex#L77)
answers `{:error, :insufficient_window}` whenever either the stream or
the connection window is smaller than the request, and the whole chunk is
queued in `pending_send` until a WINDOW_UPDATE arrives.

RFC 9113 §6.9.1: a sender "MUST NOT send a flow-controlled frame with a
length that exceeds the space available" — it says nothing about waiting
for the *whole* chunk to fit, and every other implementation sends what
fits. With the defaults (65 535-byte windows, 16 384-byte chunks) this
only bites when the remaining window is between 1 and 16 383 bytes: the
last partial chunk of every window waits for the next credit instead of
going out, which is a latency step on every large response and a stall
against a client that credits only after it has received something.
That last part is **(inferred)** — no case measures a real client, but
the arithmetic is the same as the h2spec one.

**Suggested fix.** Add `H2FlowControl.available_send/2` (the min of the
stream and connection windows) and clamp the chunk to
`min(byte_size, max_frame_size, available)` when `available > 0`; keep
the `:insufficient_window` → queue path for `available == 0`. The
END_STREAM bookkeeping already handles a chunk that is not the last.

**Severity: Medium.** Correct bytes, late. Five cases, one small change.

**Verify with:** `--cases "generic/2 http2/6.9.1 http2/6.9.2 http2/6.5.3"`.

---

## F20 — PRIORITY frames are discarded before any validation {#f20}

**Cases:** `http2/6.3/1` (PRIORITY on stream 0 → expected
`GOAWAY(PROTOCOL_ERROR)`, got timeout), `http2/6.3/2` (length other than
5 → expected `FRAME_SIZE_ERROR`, got the normal response),
`http2/5.3.1/1` (HEADERS whose priority field depends on its own stream),
`http2/5.3.1/2` (PRIORITY that depends on its own stream) — both expected
`PROTOCOL_ERROR`, got the normal response / timeout.

**Where.** [`H2FrameRouter.decode_frame/4`](../lib/reactive_proxy/proxy/streaming/h2_frame_router.ex#L431):

```elixir
# ── PRIORITY (deprecated by RFC 9113) — silently skip ────────────────────
defp decode_frame(@priority, _flags, _stream_id, _payload), do: :skip
```

and `strip_priority/2` in the HEADERS decoder drops the 5-byte priority
field without reading it. Deprecated is right (RFC 9113 §5.3.2 says
endpoints SHOULD ignore the *scheme*), but the frame-level rules still
apply: stream 0 is a connection `PROTOCOL_ERROR`, a length other than 5 a
stream `FRAME_SIZE_ERROR`, and a stream that depends on itself a
`PROTOCOL_ERROR` — all §6.3 / §5.3.1 MUSTs.

**Suggested fix.** Decode the frame far enough to check those three and
emit `{:priority, sid, dependency}`; the codec can keep ignoring the
priority itself. `strip_priority/2` gets the same self-dependency check.

**Severity: Low.** Dropped frames on a deprecated feature. Four cases,
parser-only, and it removes the one frame type that reaches the codec
unparsed.

**Verify with:** `--cases "http2/6.3 http2/5.3.1"`.

---

## F21 — Frame types the parser skips bypass the CONTINUATION interleave check {#f21}

**Cases:** `http2/4.3/2` (PRIORITY in the middle of a header block),
`http2/5.5/2` (an unknown extension frame in the middle of a header
block), `http2/6.2/1` (HEADERS without END_HEADERS followed by
PRIORITY). Expected `GOAWAY(PROTOCOL_ERROR)`; got timeout, timeout and
— for `6.2/1` — a SETTINGS ACK, which shows the connection carried on
as if nothing happened.

**Where.** [`H2FrameRouter.parse_loop/2`](../lib/reactive_proxy/proxy/streaming/h2_frame_router.ex#L190):
`parse_one/2` returns `{:skip, rest}` for PRIORITY and unknown types, and
`parse_loop` consumes them **before** `integrate/2` — the function that
holds the in-flight header block and refuses anything that is not a
CONTINUATION for the same stream. So a peer can interleave exactly the
frame types RFC 9113 §6.2 says terminate the sequence with an error, and
we keep accumulating.

**Suggested fix.** In `parse_loop`, treat `{:skip, _}` while
`state.header_acc != nil` as `{:error, :protocol_error}`. Three lines,
and it makes F20's decoded PRIORITY frame land in the same check.

**Severity: Low–Medium.** No desync we can see — the header block is
still reassembled correctly — but the peer was told nothing about a
sequence the spec requires us to abort.

**Verify with:** `--cases "http2/4.3 http2/5.5 http2/6.2"`.

---

## F22 — Request-header validation gaps, and the direct H2→H2 path has no validator {#f22}

**Cases:** nine, all served with a normal `200` where
`RST_STREAM(PROTOCOL_ERROR)` was required:

| case | what it sends | RFC 9113 |
|---|---|---|
| `http2/8.1.2/1` | a field name with uppercase letters | §8.2.1 |
| `http2/8.1.2.1/1` | an unknown pseudo-header (`:foo`) | §8.3 |
| `http2/8.1.2.1/2` | a response pseudo-header (`:status`) in a request | §8.3 |
| `http2/8.1.2.1/3` | a pseudo-header in trailers | §8.3 |
| `http2/8.1.2.1/4` | a pseudo-header after a regular field | §8.3 |
| `http2/8.1.2.2/1` | `connection: keep-alive` | §8.2.2 |
| `http2/8.1.2.2/2` | `te: trailers, deflate` | §8.2.2 |
| `http2/8.1.2.3/3` | no `:scheme` | §8.3.1 |
| `http2/8.1/1` | a second HEADERS frame without END_STREAM | §8.1 |

**Where.** Two places. The bridge's
[`validate_request_pseudo/1`](../lib/reactive_proxy/proxy/streaming/bridge/header_translator.ex#L66)
checks presence of `:method`/`:path`, duplicates, the method token, the
path form, the authority and forbidden octets — and nothing in the table
above. Trailers go through `handle_inbound_trailers/4` with no validation
at all, and a second HEADERS is treated as trailers whether or not it
carries END_STREAM. And on the direct H2→H2 path
([`do_open_holder_stream/8`](../lib/reactive_proxy/proxy/streaming/h2_holder_codec.ex#L3425))
only the forbidden-octet check runs; the comment there calls it "the
missing parity guard" for CR/LF/NUL — the rest of the validator is still
missing there, so `http2/8.1.2.3/2` (no `:method`) would be *forwarded*
to an H2 upstream, which would then refuse it on our shared connection.

`connection` and `te` are the ones with teeth: the H2→H1 bridge strips
hop-by-hop fields, but an H2 upstream reached directly gets the
connection-specific field re-encoded and is entitled to treat it as a
connection error — on a holder shared by every stream of the tenant.

**Suggested fix.** Grow `validate_request_pseudo/1` into
`validate_request/1` (ordering: pseudo before regular; allowed pseudo
set; `:scheme` required for non-CONNECT; lowercase names; `connection`,
`keep-alive`, `proxy-connection`, `transfer-encoding`, `upgrade`
refused; `te` only `trailers`), call it from both dispatch paths, and
add `validate_trailers/1` (no pseudo-headers) plus a "second HEADERS
must carry END_STREAM" check where trailers are detected. With F16 in
place the refusals come out as `PROTOCOL_ERROR` automatically.

**Severity: Medium.** The shared-holder consequence is **(inferred)** from
the code path; the nine served requests are measured.

**Verify with:** `--cases "http2/8.1 http2/8.1.2 http2/8.1.2.1 http2/8.1.2.2 http2/8.1.2.3"`.

---

## F23 — No stream-state enforcement: idle, half-closed and closed streams {#f23}

**Cases:** fourteen, in three groups.

*Idle* (frames on a stream that was never opened) — expected
`GOAWAY(PROTOCOL_ERROR)`, got a timeout or a normal response:
`http2/5.1/1` (DATA), `/2` (RST_STREAM), `/3` (WINDOW_UPDATE),
`http2/6.4/2` (RST_STREAM), `http2/5.1.1/1` (HEADERS on an
**even** stream id), `http2/5.1.1/2` (HEADERS on an id lower than one
already used).

*Half-closed (remote)* — the client sent END_STREAM, then more; expected
`STREAM_CLOSED`, got the normal response: `http2/5.1/5` (DATA),
`http2/5.1/6` (HEADERS).

*Closed* — expected `STREAM_CLOSED`, got a timeout: `http2/5.1/8`, `/9`
(DATA / HEADERS after the **client** sent RST_STREAM), `http2/5.1/11`,
`/12` (DATA / HEADERS after the exchange completed), `http2/6.1/2` (DATA
on a stream not open), `http2/6.9/2` (WINDOW_UPDATE with increment 0 —
a `PROTOCOL_ERROR` in any state, §6.9; today it is a race: if the
WINDOW_UPDATE lands while the stream is still tracked we answer
`RST_STREAM(FLOW_CONTROL_ERROR)`, the wrong code, and once the stream is
released it is ignored, which is what h2spec saw).

**Where.** [`H2HolderCodec`](../lib/reactive_proxy/proxy/streaming/h2_holder_codec.ex)
knows two things about a stream: whether it is in `state.streams`, and
`highest_inbound_sid`. The DATA handler's fall-through is "DATA on an
unknown stream — likely already RST'd. Drop."; the WINDOW_UPDATE handler
ignores untracked streams on purpose (it used to resurrect entries); the
RST_STREAM handler's `:error` branch is a no-op; HEADERS on a tracked
stream are trailers regardless of END_STREAM; HEADERS on a lower id are
decoded (to keep HPACK in step) and ignored, by a deliberate choice
recorded in the comment. Each of those was the safe local answer, and
together they mean no frame on a wrong stream is ever refused.

Measured on the live listener: DATA on stream 3 after a request on
stream 1, RST_STREAM on idle stream 3, DATA after END_STREAM on stream 1,
a second HEADERS without END_STREAM — every one is absorbed and the
original request is served normally.

**What the RFC asks, and the one subtlety.** §5.1: idle → connection
`PROTOCOL_ERROR`; half-closed (remote) and closed → stream
`STREAM_CLOSED` — **except** that after *we* sent RST_STREAM, frames
the peer had already in flight "MUST be ignored", and WINDOW_UPDATE /
RST_STREAM may arrive briefly after we sent END_STREAM and must be
ignored too. That exception is exactly what the current drop-everything
behaviour protects, and it is why the drops cannot simply become
refusals.

**Suggested fix, in two steps.**

1. *Idle* — no new state needed: a DATA / RST_STREAM / WINDOW_UPDATE /
   HEADERS-as-trailers with `sid > highest_inbound_sid`, any even `sid`,
   or a HEADERS with `sid < highest_inbound_sid` that is not tracked →
   `GOAWAY(PROTOCOL_ERROR)`. Six cases. (The lower-id case reverses the
   recorded choice to ignore; RFC 9113 §5.1.1 is a MUST and a client that
   does this is broken in a way that will not get better by being
   ignored.)
2. *Half-closed / closed* — `inbound_done?` already exists on bridge
   entries; set it for every entry and refuse DATA / HEADERS after it with
   `RST_STREAM(STREAM_CLOSED)`. For closed streams keep a bounded set of
   sids *we* reset (ignore those, per the exception) and treat everything
   else below `highest_inbound_sid` as `STREAM_CLOSED` for DATA and
   HEADERS; WINDOW_UPDATE with increment 0 → `RST_STREAM(PROTOCOL_ERROR)`
   in every state, other WINDOW_UPDATE / RST_STREAM on closed streams
   stay ignored. Eight cases.

**Severity: Medium.** No desync and no crash: every dropped frame is one
the peer should not have sent. But silent absorption on a multiplexed
connection hides a misbehaving client from both sides, and the
even-stream-id case is a client claiming server-initiated streams.

**Verify with:** `--cases "http2/5.1 http2/5.1.1 http2/6.1 http2/6.4 http2/6.9"`
(`http2/5.1.2/1` in that selection is [N5](#n5); `http2/6.9/1` and
`6.9/3` already pass).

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

## N5 — `SETTINGS_MAX_CONCURRENT_STREAMS` is advertised, not enforced — on purpose {#n5}

**Case:** `http2/5.1.2/1`. h2spec reads the limit we advertise, opens one
stream more, and expects `REFUSED_STREAM` or `PROTOCOL_ERROR`; we serve it.

Per-connection enforcement **was implemented and reverted the same day**
(2026-07-10, the note above `open_upstream_stream/4` in `H2HolderCodec`):
counting claimed entries against `advertised_max_streams` refused tens of
thousands of streams from the *compliant* load-test client at Overload,
because the claimed-entry count and the client's own view of open streams
diverge under bridge timing. The per-tenant `StreamBudget` is the real
limiter; the advertised value is a cooperative hint. Re-adding the check
needs an accounting that provably matches the client's view — that is
an open finding in its own right, but it is not a one-line fix and this
case should not be read as one.

## Working on F16–F23

* **Live probe:** `scripts/h2_live_probe.exs` — a raw `:ssl` HTTP/2 client
  against the reverse listener that prints every frame it gets back, with
  timing. No docker; it creates and removes its own certificate + site.
  Edit the `probes` list to add a shape. This is how the "got Timeout"
  cases were shown to be instant `RST_STREAM` frames with the wrong code —
  h2spec's report never prints the code of a RST it did not expect, so do
  not trust "Timeout" in a case detail without looking at the frames.

  ```bash
  TEST_TENANT_ID=<system-test-tenant-uuid> MIX_ENV=dev mix run --no-deps-check --no-start scripts/h2_live_probe.exs
  ```

* **Unit pins:** `test/support/h2_test_client.ex` drives `H2HolderCodec`
  over a loopback pair with hand-built frames — the place for a test per
  finding. Existing files to extend:
  `test/reactive_proxy/proxy/streaming/h2_frame_router_test.exs` (F20,
  F21), `h2_hpack_codec_pair_test.exs` (F17, F18),
  `h2_flow_control_test.exs` (F19), `h2_holder_codec_test.exs` and
  `h2_holder_codec_dispatch_test.exs` (F16, F22, F23),
  `bridge/header_translator_test.exs` (F22). F18's three byte strings are
  in its section; the others are the h2spec case descriptions.

* **Suite verification** needs docker and the proxy running with the
  reverse listener enabled (`REVERSE_PROXY_ENABLED=true`, TLS on `:8443`);
  each finding's "Verify with" selects only its sections. Run the full
  `h2spec-reverse` suite once at the end and compare with the baseline in
  [CONFORMANCE_TESTING.md](CONFORMANCE_TESTING.md) (147 / 110 / 36 / 1
  since F16–F18; it was 147 / 101 / 45 / 1 when these findings were
  written); the forward variant moves by exactly the same cases and is
  re-baselined at 147 / 106 / 40 / 1.

* **Order that pays:** F16 then F22 — F16 (done) makes every refusal F22
  adds come out with the right code. F21 after F20, so the decoded PRIORITY
  frame lands in the interleave check. F23's idle half before its closed
  half.

* The per-tenant System Test tenant is the one the suites use
  (`TEST_TENANT_ID`); its uuid is in the tenants table, and the API key is
  `.system_test_api_key` at the repo root.

## N6 — We refuse a trailing space in a chunk-size line, alone {#n6}

**Case:** `ours/trailing-space-chunk-size` (`http-garden-reverse`), red since
the [F1](#f1) fix. **Not a bug.**

The original F1 write-up called tightening this "optional": a trailing space
was accepted by us *and* by all three references, so it was not a
differential. It is tightened anyway, and the garden's own detail is why —
it shows all four proxies' emitted bytes for `5 \r\n`:

| proxy | emitted | shape |
|---|---|---|
| haproxy | `5\r\nhello\r\n0\r\n\r\n` | **normalised** — space dropped |
| nginx | `Content-Length: 5` + `hello` | **re-framed** — chunked → CL |
| pound | `5 \r\nhello\r\n0\r\n\r\n` | **verbatim** |
| us | `400 Bad request - invalid chunked message framing` | **refused** |

Three of those four are safe and one is not, and it is exactly the split this
file's thesis predicts: accepting leniently and **re-emitting canonically** is
safe (haproxy, nginx), **refusing** is safe (us), and accepting and
**forwarding verbatim** hands the disagreement to the backend (pound). The
garden tags us `[alone-strict]`, and that tag is doing its job: we are alone,
in the strictest of the safe options.

The normative suite agrees with the strictness —
`SMUG-CHUNK-SIZE-TRAILING-OWS` is in `http11probe-reverse`'s fixed set, and
RFC 9112 §7.1 is `chunk-size = 1*HEXDIG` with no room for OWS. So this is the
same shape as [N3](#n3): the two suites disagree and the normative one is
right. Keep the refusal; keep the case red.

---

## Still open from the other suites

Not from the garden, not triaged here, listed so this file is the one place
to start. Details in [CONFORMANCE_TESTING.md](CONFORMANCE_TESTING.md) and
[CONFORMANCE_HANDOFF.md](CONFORMANCE_HANDOFF.md).

* The **45 red h2spec cases were triaged** as [F16](#f16)–[F23](#f23) and
  [N5](#n5) (8 + 1 + 5 + 4 + 3 + 9 + 14 + 1 = 45); the HPAX Huffman crash
  that used to head this list is [F18](#f18). The forward door reproduces
  every one of them plus the four that remain of [F15](#f15) (it was nine;
  `4d0d550f` closed the five SETTINGS ones). What the earlier note
  called "17 §8.1.x hangs" turned out to be eight wrong error codes
  ([F16](#f16)) and nine validation gaps ([F22](#f22)) — the codec answers
  the first group in under a millisecond. **F16 and F17 are fixed and the
  baseline is re-measured: 147 / 110 / 36 / 1** (run `75f642e0`, 9 fixed,
  0 new failures). The 36 that remain are F19–F23 and N5
  (5 + 4 + 3 + 9 + 14 + 1 = 36).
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
