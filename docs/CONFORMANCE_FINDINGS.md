# Open proxy findings from conformance testing

Date: 2026-08-23, last updated 2026-11-21. **Fixed so far: F1–F38**
(F14, h2c prior knowledge on a cleartext upstream, on 2026-11-21). Nothing
is open in the proxy, and nothing is open in
the CONFORMANCE HARNESS: F29, F31, F32 and F33 were all FIXED 2026-08-25,
the day the first unattended sweep of all ten suites found all five — see
[2026-08-25](#sweep-2026-08-25) — and F30 (the forward garden needed host
port 80) was FIXED 2026-08-27 by giving the echo a bridge of its own, so it
no longer depends on who holds the host's port 80. F35 and F36 were found
by the 2026-08-29 sweep and fixed the same day. Harness
findings gate the others' value: they are what stops a suite from
producing a result anyone can trust.** These are defects and decisions the conformance suites surfaced,
written down so they can be worked on independently of the suites that found
them.

**Both HTTP/1.1 probe suites have no addressable red left** (2026-08-24):
`http11probe-reverse` **159 / 0 / 54** and `http11probe-forward`
**158 / 0 / 55**, the 55th skip being [N4](#n4) — the tool applying a
server's expectations to a proxy port, waived on the forward suite since
2026-08-24. The last two H1 changes were
[F25](#f25) and the reversal of F1's chunk-ext decision (candidates 23–24).

F12 and N4 were measured on 2026-08-23 by `http11probe-forward`. F13
was measured on 2026-08-23 by the `h2spec-forward` spike
([H2SPEC_FORWARD_PLAN.md](design/H2SPEC_FORWARD_PLAN.md) §2) and fixed the same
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

**Continuing this work in a fresh session?** The fixing arc landed on
`main` on 2026-08-29; the session handoff that carried its branch state
was deleted afterwards. The decisions already made are recorded in each
finding's body (so they are not silently revisited). The ranked table
below is the work queue.

**2026-08-24 — re-measured after the H1 pass (`23640c7d`), from the dev
container. SUPERSEDED the same evening by the F19–F23 fixes (`35a79d51`) —
both H2 suites are 0-failed now, see the 2026-08-25 sweep below.**
`h2spec-reverse` **110 / 36 / 1** and `h2spec-forward`
**106 / 40 / 1** — both unchanged, so the H1 work moved neither, as
predicted. The 36 reverse reds map one-to-one onto F19 (5) + F20 (4) + F21
(3) + F22 (9) + F23 (14) + N5 (1); the forward door's four extra are F15's.
The sequenced work plan for that last cluster was the H2 codec plan
(since deleted; every step in it landed on 2026-08-24).

## 2026-08-25 — the first scheduled sweep of all ten suites {#sweep-2026-08-25}

The Observatory scheduler ran every suite back to back at 05:02–05:26 UTC.
It is the first time the whole set ran unattended, on the deployed
container rather than from a developer's shell, and that is exactly what it
measured: **the five suites that produced a clean result are at their
best-ever numbers, and all four that failed outright failed on a HARNESS
defect, not a proxy defect** ([F29](#f29)–[F32](#f32)). A fifth harness
defect ([F33](#f33)) is a stale baseline the sweep made visible. The tenth
suite, `testssl-ingress`, has one red — `FS_KEMs`, [F28](#f28) — which is
being worked separately and is not re-triaged here.

**Four of the five were fixed the same day** — [F29](#f29) (both halves,
and the re-run at 08:03 UTC came back **51 / 2** with no canary failures,
the baseline exactly), [F31](#f31) (after it reproduced identically at
15:50 UTC), [F32](#f32) and [F33](#f33). [F30](#f30) is left open because
it is an environment constraint, not a defect: this host serves port 80.

| suite | run | result | reading |
|---|---|---|---|
| `h2spec-reverse` | 05:02:01 | **145 / 0 / 2** | clean — skips are [N5](#n5) and h2spec's own `http2/6.9.2/2` |
| `h2spec-forward` | 05:02:08 | **144 / 0 / 3** | clean — the same two plus [N7](#n7) |
| `autobahn-server` | 05:02:15 | **516 / 0 / 1** | clean — the skip is [N9](#n9) |
| `autobahn-client` | 05:15:47 | **ERROR** | [F32](#f32) — a 12-hour-old fuzzingserver container still owns port 9001 |
| `testssl-ingress` | 05:15:48 | 148 / 1 | `FS_KEMs` only — [F28](#f28), being handled separately |
| `testssl-reverse` | 05:17:30 | **ERROR** | [F31](#f31) — the fixture's site does not carry the scanned hostname |
| `http11probe-reverse` | 05:17:39 | **159 / 0 / 54** | clean, matches the baseline exactly |
| `http11probe-forward` | 05:18:54 | **158 / 0 / 55** | clean — the 55th skip is [N4](#n4), waived |
| `http-garden-reverse` | 05:20:04 | 38 / 15 — **INVALID** | [F29](#f29) — all three references were answering 5xx |
| `http-garden-forward` | 05:25:49 | **ERROR** | [F30](#f30) — the echo cannot take host port 80 here |

**The H2 numbers are the headline.** `h2spec-reverse` **145 / 0 / 2** and
`h2spec-forward` **144 / 0 / 3** reproduce, unattended and on the deployed
build, what `35a79d51` measured by hand on 2026-08-24 evening — F19–F23
and F15 are closed at both doors, and the last two H2 cases either side are
waived, not failing. Both HTTP/1.1 probe suites reproduce their baselines
case for case. **No suite that ran produced a new proxy finding.**

**Do not read the garden's 38 / 15 as a regression.** It is not a
comparison with anything: the three reference proxies had no working
backend for the whole run, so 53 of 53 cases canary-failed and the 15
"failures" are just the cases where we answered normally and all three
references returned 502/503/nothing. See [F29](#f29), which is also why
that run was recorded as a matrix instead of an error.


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
| [F6](#f6) | `Connection` (and `Keep-Alive`) forwarded to the upstream — **FIXED 2026-10-16** | 0 — quirks only | was Medium (spec) |
| [F7](#f7) | **Forward door:** field lines with no colon, a NUL, a high byte, or whitespace before the colon are accepted and forwarded verbatim; `Name : n` is read as `Name` and a missing body is waited for — **FIXED 2026-08-23** | 4 | was **High** |
| [F8](#f8) | **Recording:** a non-UTF-8 header name made a whole insert batch retry forever — **FIXED 2026-08-22** | 1 | was High (operational) |
| [F9](#f9) | **We answer `421` where RFC 9112 requires `400`** — a missing, empty or malformed `Host` is not a misdirected request — **FIXED 2026-08-23** | 5 → 8 | was Medium |
| [F10](#f10) | **A client-side framing error is reported as `502 upstream unreachable`** — we blame the backend for bytes the client sent — **FIXED 2026-08-23** | 7 | was Medium |
| [F11](#f11) | **We send `100 Continue` to an HTTP/1.0 client** (RFC 9110 §10.1.1 MUST NOT) — **FIXED 2026-08-23** | 1 | was Low–Medium |
| [F12](#f12) | **Forward door:** oversized header names, values, methods and header COUNTS are forwarded, where the reverse listener refuses — **FIXED 2026-08-23** (the limits existed at both doors and were never enforced on a head that had already arrived) | 3 → 5 | was Medium |
| [F13](#f13) | **Forward door, HTTP/2:** the client's SETTINGS was not ACKed until the first HEADERS arrived — a client that completes the handshake first hung (RFC 9113 §6.5.3 MUST) — **FIXED 2026-08-23** | 43 of 44 `generic` (timeout) | was Medium |
| [F14](#f14) | **FIXED 2026-11-21.** **Forward door, HTTP/2:** an `http://` upstream is dialled with **h2c prior knowledge**, so an HTTP/1.1-only origin gets `502` — the reverse door bridges the same shape | preflight; whole suite | Medium |
| [F15](#f15) | **Forward door, HTTP/2:** the HEADERS peek loop ACKs SETTINGS without validating any parameter, and ignores the connection-level frames it does not need — **FIXED 2026-08-24** (SETTINGS half by `4d0d550f`; the peek also had to take on F23's idle rule) | 9 → 8 → 0 | was Medium |
| [F16](#f16) | **H2 codec:** a malformed request is refused with `RST_STREAM(INTERNAL_ERROR)` where RFC 9113 says `PROTOCOL_ERROR` — the validator is right, the error code is wrong — **FIXED 2026-08-23** | 8 | was Low (one mapping) |
| [F17](#f17) | **H2 codec:** an HPACK static-table entry with an empty value decodes as `nil` and crashes the bridge translator — **FIXED 2026-08-23** | 1 | was Medium |
| [F18](#f18) | **H2 codec:** malformed Huffman in a header block raises inside `HPAX` and tears the connection down instead of `GOAWAY(COMPRESSION_ERROR)` — **FIXED 2026-08-23** | 0 — hidden by the close | was Medium |
| [F19](#f19) | **H2 codec:** the send window is all-or-nothing — a window smaller than the next chunk sends nothing — **FIXED 2026-08-24** | 5 | was Medium |
| [F20](#f20) | **H2 codec:** PRIORITY frames are discarded before any validation (stream 0, bad length, self-dependency) — **FIXED 2026-08-24** | 4 | was Low |
| [F21](#f21) | **H2 codec:** frame types the parser skips bypass the CONTINUATION interleave check — **FIXED 2026-08-24** | 3 | was Low–Medium |
| [F22](#f22) | **H2 codec:** request-header validation gaps (unknown/response pseudo-headers, pseudo in trailers or after a regular field, `connection`/`te`, uppercase names, missing `:scheme`, trailers without END_STREAM) — and the direct H2→H2 path runs no validator at all — **FIXED 2026-08-24** | 9 | was Medium |
| [F23](#f23) | **H2 codec:** no stream-state enforcement — frames on idle, half-closed and closed streams are silently dropped or served — **FIXED 2026-08-24** | 14 | was Medium |
| [N1](#n1) | We refuse bare-LF request heads that every reference accepts — **WAIVED 2026-08-27** (both garden doors; a decision with a named revisit trigger) | 1 × 2 suites | Not a bug |
| [N2](#n2) | The forward door routes absolute-form by its authority and ignores `Host` | 1 | Not a bug |
| [N3](#n3) | Four cases where the normative suite and the differential suite disagree — and the normative one is right | 4 | Not a bug |
| [N4](#n4) | The forward door answers `CONNECT` with `200 Connection established`, which a server-tester scores as a failure — **WAIVED 2026-08-24** (forward suite only; the reverse listener answers 405 and passes) | 1 | Not a bug |
| [N5](#n5) | `SETTINGS_MAX_CONCURRENT_STREAMS` is advertised but not enforced per connection — a deliberate revert, not an oversight — **WAIVED 2026-08-24, expected to be revisited** | 1 | Decision (taken) |
| [N6](#n6) | We refuse a trailing space in a chunk-size line where all three references forward it — alone in the strictest SAFE option — **WAIVED 2026-08-27** (both garden doors; green would mean failing the normative suite) | 1 × 2 suites | Not a bug |
| [N7](#n7) | `http2/3.5/2` is red at the forward door because two CORRECT behaviours meet — **WAIVED 2026-08-24** (skip-with-reason, forward suite only) | 1 | Not a bug |
| [N8](#n8) | `testssl-ingress` `cert_chain_of_trust` is red because the scanner's bundled OpenSSL 1.0.2 refuses the endpoint's own `CA:FALSE` leaf as a trust anchor — **WAIVED 2026-08-24** (ingress suite only) | 1 | Not a bug |
| [N10](#n10) | `testssl` `fs/FS_KEMs` cannot see our hybrid ML-KEM: the probe only sends an ML-KEM key share when that group is FIRST in `supported_groups`, and we answer a classical key share instead of forcing a HelloRetryRequest — **WAIVED 2026-08-24** (both testssl suites) | 1 × 2 suites | Not a bug |
| [N9](#n9) | Autobahn `6.1.2` is red because the Bandit echo fixture behind the relay closes 1008 on a zero-byte continuation frame — the relay forwarded every byte — **WAIVED 2026-08-24** (server suite only) | 1 | Not a bug |
| [N11](#n11) | `testssl-reverse` `cert_revocation` grades the certificate the SUITE minted, which can never carry revocation URIs — **WAIVED 2026-08-25** (reverse suite only; still scored on the ingress) | 1 | Not a bug |
| [F24](#f24) | **Forward door:** error responses claim `Connection: keep-alive` and then close the socket; the reverse door says `close` — **FIXED 2026-11-15** | 0 — no suite measures it | was Low |
| [F25](#f25) | **Both doors:** a trailer section that is not the RFC grammar (a bare LF after the last chunk) is buffered forever instead of refused — the client times out — **FIXED 2026-08-24** | 1 (+1 already green) | was Medium |
| [F28](#f28) | **Both TLS listeners:** no post-quantum key exchange is offered — the container's BEAM links OpenSSL 3.0, which has no ML-KEM, so `ssl:groups(:default)` has no `x25519mlkem768`. Carried a WRONG `[scanner]` label until 2026-08-24 — **FIXED 2026-08-24** (base image bookworm → trixie; red until each instance rebuilds) | 1 (`FS_KEMs`, both suites) | was Low |
| [F27](#f27) | **Both TLS listeners:** OTP's default suite list includes four static-ECDH suites, which do key agreement with the certificate's own key — no forward secrecy, and contrary to `keyUsage: digitalSignature` on any public-CA EC certificate; invisible while the listeners served RSA certificates — **FIXED 2026-08-24** | 1 (`cert_keyUsage`, only with an EC certificate) | was Medium |
| [F26](#f26) | **Both doors:** the 4 KiB chunk-size-line cap was enforced only while the line was still arriving, so a line that arrived WITH its CRLF skipped it — an 80 KB extension was forwarded — **FIXED 2026-08-24** | 1 (flapping) | was Low–Medium |
| [F29](#f29) | **Harness, `http-garden-*`:** run from the app container, the compose bind `./tools` resolves against the HOST filesystem, so each reference transducer's forked echo is missing and every reference answers 5xx — and the run is still recorded as a matrix — **FIXED 2026-08-25** (both halves: the compose project directory is translated, and a run whose reference canaries all failed is now an error) | 15 (all bogus) | **High** (harness) |
| [F30](#f30) | **Harness, `http-garden-forward`:** the echo must publish host port 80 (the corpus says `Host: a`), which the host's own web server owns — the suite could not start here — **FIXED 2026-08-27** (the echo runs on a bridge of its own, `conformance-garden-echo-net` at `172.31.244.10`, and publishes nothing; `/etc/hosts` maps `a` there) | whole suite | Medium (harness) |
| [F31](#f31) | **Harness, `testssl-reverse`:** the site fixture is hardcoded to `localhost` / `host.docker.internal`, so a scan named by an operator hostname hits unknown SNI, the listener cancels the handshake, and testssl reports "not a TLS server" — **FIXED 2026-08-25** (the fixture site and its certificate are built from the scanned name, which also becomes the leaf CN) | whole suite | Medium (harness) |
| [F32](#f32) | **Harness, `autobahn-client`:** a fuzzingserver container from an earlier run is never reaped and keeps port 9001, so every later run refuses to start — **FIXED 2026-08-25** (a leftover from another run is reaped, then the port is re-checked) | whole suite | Medium (harness) |
| [F33](#f33) | **Harness, `h2spec-forward`:** the reverse baseline is ranked by filename, and the pre-rename `conformance_h2spec_*` name always sorts above `conformance_h2spec-reverse_*` — the forward suite diffs against a stale pre-fix report forever — **FIXED 2026-08-25** (rank on the stamp the filename carries, not the filename) | 46 phantom `differing` | Low–Medium (harness) |
| [F34](#f34) | **Both TLS listeners:** OTP keeps RFC 8446's SHA-1 legacy schemes in the supported list it uses for TLS 1.2 too, so a client whose `signature_algorithms` offer has nothing better is answered with an `RSA+SHA1` ServerKeyExchange — real, measured on the wire, and not the fixture's fault — **FIXED 2026-08-27** (`signature_algs` pinned to OTP's TLS 1.3 defaults minus the two SHA-1 schemes, at both front doors) | 1 (`FS_TLS12_sig_algs`) | was Low |
| [F35](#f35) | **Forward door, HTTP/2:** a PRIORITY error (self-dependency, bad length) arriving BEFORE the first HEADERS fell through the peek loop's catch-all and was never answered — both sides waited, h2spec timed out; a regression from the `56fc1d3d` per-stream downgrade, which the reverse door handles because it dispatches straight into the codec — **FIXED 2026-08-29** (the peek halts on `{:priority_error, _, reason}` with the codec's own codes) | 1 (`http2/5.3.1/2`) | was Medium |
| [F36](#f36) | **Harness, `http-garden-reverse`:** with our own backend dead for the whole run (the shared tenant had been left at `outbound_protocol_preference: :http2`, so every well-formed request bridged to h2c at an HTTP/1.1-only echo), the run was diffed into 51 phantom `[poisoned]` findings instead of being refused — the F29 gate checked the references' canaries and deliberately not ours — **FIXED 2026-08-29** (`validity_problems/2` applies the same rule to `us`; `Fixtures.steer_warnings/1` warns on an H2 outbound preference, and both doors now warn about enabled pipelines, mocks and spies) | 51 (all bogus) | Medium (harness) |
| [F37](#f37) | **H2 codec, response direction:** an upstream response whose `DATA` does not add up to its `content-length` was forwarded whole and recorded as completed, where RFC 9113 §8.1.1 says an intermediary MUST NOT forward it — **FIXED 2026-09-29** (the codec counts response `DATA` and resets the stream with `PROTOCOL_ERROR`), and the same-protocol **request** direction was uncounted too — **FIXED 2026-09-29** | 0 — no suite reaches either | was Medium (spec) |
| [F38](#f38) | **Both doors, response direction:** an HTTP/1.0 client was sent `Transfer-Encoding: chunked` and the chunked framing (RFC 9112 §6.1 MUST NOT) — relayed from a chunked upstream, or written by the codec itself for a body over a pipeline's hold, a held body sent as it was, a large mock, or the H1→H2 bridge — **FIXED 2026-10-12** (decoded and close-delimited when the length is not known, `Content-Length` when it is) | 0 — no suite sends HTTP/1.0 to a chunked origin | was Medium (spec) |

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
| ~~7~~ | ~~Clamp a DATA chunk to the available send window instead of refusing it~~ **DONE 2026-08-24** — `h2spec-reverse` 115 / 31 / 1, **+5 fixed / 0 new** (`generic/2/2`, `generic/2/3`, `http2/6.5.3/1`, `6.9.1/1`, `6.9.2/1`) | F19 | 5 h2spec | one clause (plan step 1) |
| ~~8~~ | ~~Decode PRIORITY far enough to validate it~~ **DONE 2026-08-24** — with #9 and #21: `h2spec-reverse` 122 / 24 / 1 and `h2spec-forward` 118 / 28 / 1, **+7 fixed / 0 new** on both doors | F20 | 4 h2spec | parser only |
| ~~9~~ | ~~Run the CONTINUATION interleave check on skipped frames too~~ **DONE 2026-08-24** — see #8 | F21 | 3 h2spec | parser only |
| ~~10~~ | ~~Answer a client framing error with `400`, never `502`~~ **DONE 2026-08-23** | F10 | 8 probe + 2 hangs | fell out of #5, plus a reason tag |
| ~~11~~ | ~~Idle-stream frames → `GOAWAY(PROTOCOL_ERROR)` (sid above the highest, even sid, lower sid)~~ **DONE 2026-08-24** — `h2spec-reverse` 139 / 7 / 1 (**+8**: the six, plus `5.1/9` and `5.1/12` borrowed from #17); `h2spec-forward` 131 / 15 / 1 (**+4** — the four idle NON-HEADERS cases land before the first HEADERS, so they belong to the peek and move with #18) | F23 (idle half) | 6 h2spec | small |
| ~~12~~ | ~~Do not forward `100 Continue` to an HTTP/1.0 client~~ **DONE 2026-08-23** | F11 | 1 probe | one guard |
| ~~13~~ | ~~Drop `RSA+SHA1` from the TLS 1.2 signature algorithms~~ **DONE 2026-08-27** — `signature_algs: TLSConfig.server_signature_algs/0` (OTP's TLS 1.3 defaults; the `-- sha1` in that function is belt-and-braces, since OTP 29's `:default` list already carries neither — what removes SHA-1 is pinning the option at all, because *unset* means the wider `:all` list) at BOTH front doors, plus `signature_algs_cert: server_signature_algs_cert/0` on the INGRESS only (OTP's full list, so SHA-1-signed peer certificates keep working). ⚠️ Fully closed at the reverse door; **narrowed, not closed, at the ingress** — OTP picks the handshake signature out of the cert list too, so a narrowing client still gets `RSA+SHA224` there (asserted in `secure_ingress_tls_accept_test.exs`, accepted 2026-08-27, see below). The 2026-08-24 note that "an explicit `signature_algs:` changed nothing" is superseded: it did move the finding, and what actually broke back then was pinning the TLS **1.2** default list, which carries no TLS 1.3 scheme at all — that regression is what the pin below avoids by starting from the TLS 1.3 list | F34 | 1 testssl-reverse | one option, at two doors |
| ~~14~~ | ~~Forward-door request-head validation parity with the reverse ingress~~ **DONE 2026-08-23** | F7, F12 | 26 probe + 7 garden | shared the validator |
| ~~15~~ | ~~Extend `HeaderTranslator.validate_request_pseudo/1` and run it on the direct H2→H2 path~~ **DONE 2026-08-24** — grown into `validate_request/1` (+ `validate_trailers/1`), called from BOTH dispatch paths: `h2spec-reverse` 131 / 15 / 1, `h2spec-forward` 127 / 19 / 1 | F22 | 9 h2spec | medium |
| ~~16~~ | ~~Refuse bare CR, obs-fold, control/NUL bytes in field values, non-ASCII request targets~~ **DONE 2026-08-23** (reverse door only) | F3, F4 | 7 probe + 2 garden | one guard |
| ~~17~~ | ~~Half-closed / closed stream tracking~~ **DONE 2026-08-24** — three closed-sid flavours (`:we_reset` ignore / `:peer_reset` stream error / `:completed` **connection** error): `h2spec-reverse` **145 / 1 / 1**, only N5 left; `h2spec-forward` 137 / 9 / 1 | F23 (rest) | ~~8~~ **6** h2spec (`5.1/9` and `5.1/12` fell to #11) | medium — see F23 |
| ~~18~~ | ~~Validate settings in the peek loop, then answer the connection-level errors it ignored~~ **DONE 2026-08-24** — option A: PUSH_PROMISE, zero-increment and overflowing connection WINDOW_UPDATE, **and the idle-stream rule** (`5.1/{1,2,3}`, `6.4/2` arrive before the first HEADERS, so the codec that holds that rule never starts). `h2spec-forward` **144 / 1 / 2**, `differing` 4 → 1 → 0 (waived) | F15 | ~~4~~ **7** h2spec-forward + [N7](#n7) waived | plan step 6 |
| ~~19~~ | ~~`Transfer-Encoding` list parsing~~ **DONE 2026-08-23** | F2 | 2 garden | small |
| ~~20~~ | ~~Version and request-target syntax (`HTTP/1.32`, `HTTP/01.01`, `GET *`)~~ **DONE 2026-08-23** | F5 | 3 probe + 1 garden | small |
| ~~21~~ | ~~**Forward door:** map the router's `{:frame_parse, reason}` and `{:hpack_decode, _}` to their RFC codes in `Http2Handler.goaway_error_code/1`~~ **DONE 2026-08-24** — `{:frame_parse, :frame_size_error}` → `0x6`, every other `{:frame_parse, _}` → `0x1`, `{:hpack_decode, _}` → `0x9`, everything else still `0x0D`. `:header_block_too_large` deliberately maps to `0x1`, not `ENHANCE_YOUR_CALM`: the codec answers every router error with `GOAWAY(PROTOCOL_ERROR)` from one site, and lockstep is the point | F20, F21 (forward door) | 0 new — keeps the doors in lockstep | four clauses (plan step 2) |
| ~~22~~ | ~~Give `ProxyHelpers.send_error_response/5` an explicit `Connection` value and send `close` from the paths that close~~ **DONE 2026-11-15** — the audit found every caller closes, so both error writers say `close` (see F24) | F24 | 0 cases — no suite measures it | small, but audit the call sites |
| ~~23~~ | ~~Parse the chunk-ext grammar in full — reverses the F1 decision~~ **DONE 2026-08-24** — `H1Grammar.chunk_ext?/1`; `http11probe` **+2 at each door** (`SMUG-CHUNK-BARE-SEMICOLON`, `SMUG-CHUNK-EXT-INVALID-TOKEN`) | F1 | 2 probe × 2 doors | one scanner |
| ~~24~~ | ~~Refuse a trailer section that cannot become valid, instead of buffering it~~ **DONE 2026-08-24** — `scan_trailer_section/1`; closed the last non-deliberate red the H1 probes had | F25 | 1 probe × 2 doors | small |

Not candidates: N1–N5, the testssl `cert_extlifeSpan` / `HSTS` / `BREACH`
/ `cert_revocation` findings (decision, fixture, fixture, fixture) —
`FS_KEMs` WAS on this list as a "scanner artifact" and has been removed:
it is real, see [F28](#f28) and Autobahn `6.1.2` (fixture — waived, [N9](#n9)).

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

**Where:** [`H1ChunkedDecoder.parse_chunk_size/1`](../lib/alternera/proxy/streaming/h1_chunked_decoder.ex#L226)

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
    [size] ->
      parse_hex_size(size)

    [size, ext] ->
      case parse_hex_size(size) do
        {:ok, n} ->
          if H1Grammar.chunk_ext?(ext), do: {:ok, n}, else: {:error, :invalid_chunk_ext}

        :error ->
          :error
      end
  end
end
```

**~~The chunk-ext grammar is deliberately NOT parsed in full.~~ REVERSED
2026-08-24 — it is now parsed in full.** The original call was that nothing
downstream reads extensions and a strict token/quoted-string parser would
refuse real clients for no gain, so only a control character (bare CR, LF,
NUL, DEL) inside the extension was refused. That left two probe cases red on
purpose, `SMUG-CHUNK-BARE-SEMICOLON` and `SMUG-CHUNK-EXT-INVALID-TOKEN`, on
the reasoning that both are extension *syntax* and neither moves the chunk
boundary.

The reasoning was wrong in one specific way, and the paragraph above it says
why: **we forward the size line's original bytes.** "Neither moves the chunk
boundary" is true of how *we* read the line — it says nothing about how the
upstream reads it. A malformed extension we accept is one the backend may
refuse, and that disagreement is the smuggling, exactly as with the sizes
this finding already tightened. The cost that was predicted did not
materialise: the grammar is ~60 lines
(`H1Grammar.chunk_ext?/1`), and the one extension deployed at scale — AWS
SigV4 streaming's `;chunk-signature=<hex>` — is `token "=" token` and passes.
A quoted-string may contain `;`, so splitting on `;` is not enough; the
implementation is a scanner. Refusals report `:invalid_chunk_ext` (400 on the
request side, 502 on the response side) rather than the older
`:invalid_chunk_size`.

Both cases now pass at **both** front doors.

**Scope — wider than the reverse listener.** The same decoder parses
**upstream response bodies** in
[`H1Connection`](../lib/alternera/proxy/streaming/h1_connection.ex#L1399),
so neither the old leniency nor the new strictness is confined to the request
direction or to the reverse path: both apply to the forward proxy on `:8888`
too, and to responses coming back from an upstream. The response-direction
consequence (a lenient upstream desyncing us against our own client) is still
**(inferred)** — it follows from the shared decoder, but no case measures it,
and the probes only drive the request side. An upstream that emits malformed
extensions now surfaces as a 502 where it was previously passed through; that
is the intended trade, but it is the one behaviour change here that no suite
covers.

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
[`H1Grammar.transfer_codings/1`](../lib/alternera/proxy/streaming/h1_grammar.ex),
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

**Where:** [`H1PoolForwarder.chunked_final_te?/1`](../lib/alternera/proxy/streaming/h1_pool_forwarder.ex#L2405)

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
in [`validate_request_head_framing/2`](../lib/alternera/proxy/streaming/h1_pool_forwarder.ex#L2224)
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
`BYTE_FAITHFUL_FORWARDING.md` (since deleted), was **stale** —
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
([h1_pool_forwarder.ex:1606](../lib/alternera/proxy/streaming/h1_pool_forwarder.ex#L1606))
only runs over header lists that the **rule engine rebuilt** (now the pipeline engine) — its own
comment says "verbatim client headers never pass through here, so there is
no fidelity cost", which is precisely the gap. The H1→H2 bridge *is*
protected: [`HeaderTranslator.validate_regular_fields/1`](../lib/alternera/proxy/streaming/bridge/header_translator.ex#L141)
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
[`upstream_request_line/4`](../lib/alternera/proxy/streaming/h1_pool_forwarder.ex#L2338),
which already rewrites absolute-form targets to origin-form and is the
natural home. Low priority.

---

## F6 — `Connection` and `Keep-Alive` forwarded to the upstream — FIXED {#f6}

**Fixed 2026-10-16.** `H1PoolForwarder.strip_connection_lines/1` (since
2026-12-01 `strip_hop_lines/1`, which drops the upgrade offer in the same
pass) drops
`Connection`, `Keep-Alive` and every field `Connection` names from the
upstream request block at the wire, before the reverse `Host` and
forwarded-headers policies run, so it applies at both doors (the reverse
door forwards through the same `do_proxy_exchange/3`). A named `Host`,
`Content-Length` or `Transfer-Encoding` is still sent: the upstream frames
and routes the request by them, and dropping a framing field would let a
client make the upstream read its body as the next request on a shared
connection. The HTTP/2 paths already dropped all of this (`HeaderTranslator`).

**What the monitor shows.** The strip is late, like the upgrade offer's
(`@upstream_strip_at_send_headers`), not in `@upstream_strip_request_headers`
at parse. So the recorded request keeps the client's `Connection` as sent,
and the client's keep-alive decision (`keep_alive_from/2`), dispatch and
pipeline matching still read it. The recording shows what the client sent;
the wire carries less. This is the same trade the upgrade offer already
makes. The alternative (strip at parse, record the wire) would have needed
the keep-alive decision taken before the scrub, and it would have hidden from
the monitor what a client asked for.

**The pooling cost, measured.** It was not only spec. A pipeline's Request
step (`Proxy.ForwardCall`) wrote `connection: close` on its call so that its
in-process handler would serve one request, and the header went upstream
with the call. On 2026-10-16 every such call to an HTTPS API (17 of 17)
came back `Connection: close` and opened a new TCP+TLS connection
(35–66 ms of handshake, 68–111 ms per call). A plain forward client sending
`keep-alive` to the same host reused its connection (43 ms on the reused
one). ForwardCall now sends no `Connection` at all: its handler is told by
`:forward_call` to serve one request (`keep_alive?` false). The strip above
also covers it.

Reading the same data turned up a bookkeeping bug next to it: a worker
dialed by the caller and then dropped (`{:close, result}`) left its
`outbound_connections` row open forever with `total_request_count: 0`,
because the pool's copy of the worker never had the socket or the row id.
The codec now returns `{:close, result, conn}` where it holds the conn, and
`H1ConnectionPool.run_checked_out/3` closes that conn and its row.

The finding as first written:

**Cases: none — this one is invisible in the case matrix.** It shows only
in `observations.quirks`, and that is the interesting part.

The probed quirks from the baseline run:

```
alternera  added=[X-Forwarded-For, X-Forwarded-Host, X-Forwarded-Proto]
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

**Where:** [`@upstream_strip_request_headers`](../lib/alternera/proxy/streaming/h1_pool_forwarder.ex#L84)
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
   ([`response_head_keep_alive?/2`](../lib/alternera/proxy/streaming/h1_connection.ex#L1290))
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

**Where.** `lib/alternera/proxy/streaming/http1_head.ex`
(`parse_header_lines/1`, `header_lines/1`) and the front-door
`parse_peeked_head/1`. The strict grammar already exists in
`ReverseProxy.Ingress` (via `:erlang.decode_packet`); the forward door
needs the same refusal for field lines that are not `token ":" OWS value`,
and the forwarder must never emit a line it dropped from its parsed view.

**Verify with:** the four cases above on `http-garden-forward` go
`alone-strict`/pass; the reverse suite must not move.

## F8 — A non-UTF-8 header name stalled an ExchangeBuffer batch forever — FIXED {#f8}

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
   `config :alternera, :recording_retry, max_age_ms:` (default 10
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

**Where.** `lib/alternera/proxy/recording_retry.ex` (`classify/1`,
`salvage_row_by_row/5` with `exhausted?`, `max_age_ms/0`) and the
`:retriable` branch of each buffer (`ExchangeBuffer`,
`WebSocketMessageBuffer`, `WebSocketSessionBuffer`, `TestExecutionBuffer`).
Still open, separately: whether header names should be sanitised (or stored
as bytea) before they reach a `jsonb`/`text` column at all — today the
exchange with the `\x85` header is simply not recorded.

**Verify with:** run `trophy/06` on the forward suite and watch
`logs/debug.log` — one "rejected … salvaging row-by-row" line and one
"QUARANTINED" line, then silence. Unit: `test/alternera/proxy/recording_retry_test.exs`.

## F9 — `421` where RFC 9112 requires `400` — FIXED {#f9}

**Fixed 2026-08-23.** A `valid_host_field?/1` guard in
[`Ingress.route_by_host/3`](../lib/alternera/reverse_proxy/ingress.ex)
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
[`Ingress.route_by_host/3`](../lib/alternera/reverse_proxy/ingress.ex)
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
[`h1_pool_forwarder.ex`](../lib/alternera/proxy/streaming/h1_pool_forwarder.ex)
emits the interim on seeing the expectation and strips the header, without
consulting the request version. The fix is one guard on `parsed.version`
— and RFC 9110 says to ignore the expectation, so the `Expect` header
should keep being stripped either way.

**Severity: Low–Medium.** Needs an HTTP/1.0 client that sends
`Expect: 100-continue`, which is rare — but the failure mode is a
desynchronised response stream, which is the expensive kind.

**~~Adjacent:~~ FIXED 2026-08-24.** Two cases used to hang rather than
decide — `SMUG-CHUNK-EXT-LF` (`5;\nhello`) and `SMUG-CHUNK-LF-TRAILER`
(`0\r\n\n`) waited for bytes that would never arrive until the client timed
out. Both are RFC-May, so neither was a violation, but a bounded wait is
better than an unbounded one and refusing is better still. See
[F25](#f25) — both now answer 400 at both doors.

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

## F13 — The forward door's H2 handshake never ACKs SETTINGS before the first request — FIXED {#f13}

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
`test/alternera/proxy/http2_handler_peek_handshake_test.exs` and the
"prefix SETTINGS … not ACKed again" case in `H2HolderCodecTest`. What the
fix deliberately leaves for the suite to measure: plan §3.3.

---

## F14 — A cleartext upstream is dialled with h2c prior knowledge, so an HTTP/1.1 origin gets a 502 — FIXED {#f14}

**Fixed 2026-11-21**, the way TLS already worked. The holder still dials
an `http://` upstream with the h2c preface, so an origin that speaks h2c
(a gRPC service, say) keeps HTTP/2 end to end. When the origin answers
the preface with an HTTP/1.x status line, `H2Connector` fails the dial as
`:h2c_answered_http1` rather than as a frame error; the codec treats it as
it treats an ALPN refusal, serving the stream over the H2→H1 bridge (no
request byte has gone out yet), and `H2AlpnCache` remembers the origin for
`:h2_alpn_no_h2_ttl_ms`, so the next request costs one HTTP/1.1 dial.
`streaming_bridge_h2_to_h1: :disabled` still refuses the fallback, and a
tenant without `http1` outbound gets the named 502 `protocol_not_allowed`
instead of "upstream unreachable". Not recognised: an origin that closes,
stays silent, or answers without an `HTTP/1.` status line (a bare error
page); those still end in a 502. Tested in
`ForwardProxyH2cAuthTest` (served after one attempt, then remembered) and
`H2ConnectorTest`. A static "cleartext means HTTP/1.1" rule was tried first
and dropped: it downgraded h2c origins. `h2spec-forward` still pins the
outbound list to `[http1]`, now only to hold the upstream leg constant.

The finding as measured:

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

### Not the cause of the garden canary failures (corrected 2026-11-21)

This entry used to say both `http-garden` variants could score 53/53
canary failures because of F14. They cannot: the garden sends HTTP/1.1,
which never reaches the HTTP/2 codec. The HTTP/2 frames its echo received
on 2026-08-24 came from the HTTP/1.1 door's H1→H2 bridge, engaged by a
leftover `outbound_protocol_preference: :http2` (found 2026-08-29; see
`Fixtures.warn_upstream_protocol_steering/2`, which now warns about it
before a run).

Workaround before the fix, and what the suite still does: narrowing the tenant's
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

## F15 — The HEADERS peek loop ACKs SETTINGS blind and ignores the rest — FIXED {#f15}

**Fixed 2026-08-24** (plan step 6). `answer_control_frames_inline/4` now
refuses a client-sent PUSH_PROMISE, a zero-increment connection WINDOW_UPDATE,
and connection WINDOW_UPDATEs whose running total passes 2^31-1 — the running
total is why the window is threaded through the read loop rather than checked
per frame. It also carries **F23's idle-stream rule**, which this finding did
not anticipate: `5.1/{1,2,3}` and `6.4/2` send their frame BEFORE any HEADERS,
so the codec that holds that rule never starts and there is no replay to fall
through to. The accumulator tracks whether a HEADERS has been seen, because an
ordinary POST arrives as HEADERS + DATA in one batch and that DATA is legal.
`h2spec-forward` **144 / 1 / 2**; the four `differs-from-reverse` entries are
down to zero (`3.5/2` waived — [N7](#n7)).


**Half fixed 2026-08-23, and not by this work.** `4d0d550f` ("Fix recording
data loss, H2 peek ACKs and WS pmd recording") calls
`H2FrameRouter.validate_settings/1` in the peek loop, so the five ACK-shaped
cases below (`http2/6.5.2/1–4`, `http2/6.9.2/3`) now answer `GOAWAY` on both
doors. That commit is an ancestor of `main` but not of the sha the nine-case
baseline ran at, so the first `h2spec-forward` measurement simply predates
it. **Four cases remain**, all of them the "ignores the frame, waits out the
timeout" half: `http2/6.9/1`, `6.9.1/2`, `8.2/1`, `3.5/2`. Re-measured
2026-08-23: forward 147 / 106 / 40 / 1, four differing from reverse;
confirmed unchanged 2026-08-24. Fix: option A, three inline answers in
the peek (step 6 of the H2 codec plan, since deleted). `3.5/2` is the
odd one out: over plain h2c the preface *is* the protocol detection, so
bytes that are not `PRI * HTTP/2.0` are an HTTP/1.1 request or garbage,
not "an invalid H2 preface" — the door can only know the client meant
HTTP/2 where ALPN said `h2` (the TLS leg, CONNECT-MITM). The plan
recommends answering `GOAWAY(PROTOCOL_ERROR)` there and recording the
plain-h2c case as a note (proposed N7).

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
([H2SPEC_FORWARD_PLAN.md](design/H2SPEC_FORWARD_PLAN.md) §3.2-B): teach the peek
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
([h2_holder_codec.ex](../lib/alternera/proxy/streaming/h2_holder_codec.ex))
map `{:malformed_request, _}`, `{:content_length_overflow, _, _}` and
`{:content_length_underflow, _, _}` to `PROTOCOL_ERROR`. All eight cases are
green — and now answer in 2–6 ms instead of scoring as h2spec's 3 s timeout.
Regression tests: `test/alternera/proxy/streaming/h2_holder_codec_protocol_error_test.exs`.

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

**Where.** [`HeaderTranslator.validate_request_pseudo/1`](../lib/alternera/proxy/streaming/bridge/header_translator.ex#L66)
already rejects all eight shapes (required pseudo-headers, duplicates,
a `:path` that is not origin-form), and the translator's request-body
framing catches the content-length mismatch
(`{:content_length_overflow, declared, sent}`). The refusal reaches the
codec as `{:exchange_failed, reason}` and is mapped by
[`h2_internal_error_for/1`](../lib/alternera/proxy/streaming/h2_holder_codec.ex#L3701),
which knows `:no_capacity` / `:goaway` / `:pool_full` and sends
`INTERNAL_ERROR` for everything else. (Since 2026-10-16 an upstream
failure before the head is answered 502 there instead of reset,
`refuse_bridge_failure/3`; the malformed-request reasons classify as
`proxy_refused` and are still reset, now with `PROTOCOL_ERROR`.)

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

**Where.** [`H2HpackCodecPair.decode/2`](../lib/alternera/proxy/streaming/h2_hpack_codec_pair.ex#L37)
returns `HPAX`'s list as-is. The encode side of the same module already
coerces non-binary values because `HPAX.encode/3` raises on them — the
decode side has the mirror-image gap.

**The fix.** Normalise in `decode/2`, so every consumer (pipelines, recording, the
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

## F19 — The send window is all-or-nothing, so a partial window sends nothing — FIXED {#f19}

**Fixed 2026-08-24** (plan step 1). `try_send_data_chunks/4` now sizes each
chunk as `min(byte_size, max_frame_size, H2FlowControl.available_send/2)` and
only parks the payload in `pending_send` when the available window is
genuinely 0; the send body moved to `send_one_data_chunk/5` so the clamp reads
as a guard. `h2spec-reverse` **115 / 31 / 1**, `+5 fixed / 0 new` — all five
cases below. Pinned by "F19: a DATA chunk is clamped to the available send
window" in `h2_holder_codec_test.exs` (SETTINGS `INITIAL_WINDOW_SIZE=1`, a
2-byte body, DATA(1) → WINDOW_UPDATE(1) → DATA(1, END_STREAM)), confirmed
failing without the clamp.


**Cases:** `generic/2/2`, `generic/2/3`, `http2/6.5.3/1`,
`http2/6.9.1/1`, `http2/6.9.2/1`. All five set
`SETTINGS_INITIAL_WINDOW_SIZE` to 1 (or shrink it to 1 mid-stream), send
a request whose response body is 2 bytes, and expect a 1-byte DATA frame.
All five report "expected DATA Frame (length:1) … got HEADERS Frame
(length:89)": we send the response HEADERS and then nothing, and the case
times out waiting for the single byte the window allows.

**Where.** [`try_send_data_chunks/4`](../lib/alternera/proxy/streaming/h2_holder_codec.ex#L4817)
sizes each chunk as `min(byte_size(bytes), max_frame_size)` and asks
`H2FlowControl.consume_send/3` for exactly that many bytes;
[`consume_send/3`](../lib/alternera/proxy/streaming/h2_flow_control.ex#L77)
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

**Suggested fix.** Clamp the chunk to
`min(byte_size, max_frame_size, available)` when `available > 0`; keep
the `:insufficient_window` → queue path for `available == 0`. The
END_STREAM bookkeeping already handles a chunk that is not the last.
*(2026-08-24: `H2FlowControl.available_send/2` — the min of the two
windows, floored at 0 — **already exists** at `h2_flow_control.ex:126`,
added for the synthetic-response accounting; nothing on the DATA path
calls it. The fix is one clause in `try_send_data_chunks/4` —
step 1 of the H2 codec plan, since deleted.)*

**Severity: Medium.** Correct bytes, late. Five cases, one small change.

**Verify with:** `--cases "generic/2 http2/6.9.1 http2/6.9.2 http2/6.5.3"`.

---

## F20 — PRIORITY frames are discarded before any validation — FIXED {#f20}

**Fixed 2026-08-24** (plan step 2). `decode_frame/4` now decodes PRIORITY:
stream 0 → connection `PROTOCOL_ERROR`, `stream_dep == sid` → `PROTOCOL_ERROR`,
any length but 5 → `{:priority_error, sid, :frame_size}`, which the codec
answers with `RST_STREAM(FRAME_SIZE_ERROR)` — a stream error, as §6.3 requires,
rather than tearing down a connection every other tenant stream shares.
`strip_priority/2` took the stream id and gained the same self-dependency check
for a HEADERS priority field. A valid frame emits `{:priority, sid, dep}`,
which the codec ignores explicitly — the deprecation is of the SCHEME, not the
frame's rules.


**Cases:** `http2/6.3/1` (PRIORITY on stream 0 → expected
`GOAWAY(PROTOCOL_ERROR)`, got timeout), `http2/6.3/2` (length other than
5 → expected `FRAME_SIZE_ERROR`, got the normal response),
`http2/5.3.1/1` (HEADERS whose priority field depends on its own stream),
`http2/5.3.1/2` (PRIORITY that depends on its own stream) — both expected
`PROTOCOL_ERROR`, got the normal response / timeout.

**Where.** [`H2FrameRouter.decode_frame/4`](../lib/alternera/proxy/streaming/h2_frame_router.ex#L431):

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

## F21 — Frame types the parser skips bypass the CONTINUATION interleave check — FIXED {#f21}

**Fixed 2026-08-24** (plan step 2). `parse_loop/2`'s `{:skip, rest}` clause is
now guarded on `header_acc == nil`; a skipped frame arriving mid-header-block
is `{:error, :continuation_interleaved}`. F20's decoded PRIORITY lands in the
same check through `integrate/2`, which is why the two shipped together.


**Cases:** `http2/4.3/2` (PRIORITY in the middle of a header block),
`http2/5.5/2` (an unknown extension frame in the middle of a header
block), `http2/6.2/1` (HEADERS without END_HEADERS followed by
PRIORITY). Expected `GOAWAY(PROTOCOL_ERROR)`; got timeout, timeout and
— for `6.2/1` — a SETTINGS ACK, which shows the connection carried on
as if nothing happened.

**Where.** [`H2FrameRouter.parse_loop/2`](../lib/alternera/proxy/streaming/h2_frame_router.ex#L190):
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

## F22 — Request-header validation gaps, and the direct H2→H2 path has no validator — FIXED {#f22}

**Fixed 2026-08-24** (plan step 3). `validate_request_pseudo/1` grew into
`validate_request/1` (the old name delegates) and gained, in order: the
injection guards first, then pseudo-before-regular, the allowed pseudo set,
`:scheme` required for non-CONNECT, lowercase field names, the
connection-specific set and `te: trailers` only. New `validate_trailers/1`
refuses a pseudo-header in a trailer section. `H2HolderCodec` now calls the
validator from `do_open_holder_stream/8` — the direct H2→H2 path's
forbidden-octet scan that called itself "the missing parity guard" is gone —
and refuses a second HEADERS without END_STREAM (§8.1) before the trailer
path sees it. All nine cases green at both doors.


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
[`validate_request_pseudo/1`](../lib/alternera/proxy/streaming/bridge/header_translator.ex#L66)
checks presence of `:method`/`:path`, duplicates, the method token, the
path form, the authority and forbidden octets — and nothing in the table
above. Trailers go through `handle_inbound_trailers/4` with no validation
at all, and a second HEADERS is treated as trailers whether or not it
carries END_STREAM. And on the direct H2→H2 path
([`do_open_holder_stream/8`](../lib/alternera/proxy/streaming/h2_holder_codec.ex#L3425))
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

## F23 — No stream-state enforcement: idle, half-closed and closed streams — FIXED {#f23}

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

**Where.** [`H2HolderCodec`](../lib/alternera/proxy/streaming/h2_holder_codec.ex)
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

## N1 — We refuse bare-LF request heads; every reference accepts them — WAIVED {#n1}

**Case:** `trophy/16-bare-lf-head` (`alone-strict`).

`GET / HTTP/1.1\nHost: a\nConnection: close\n\n` gets a `400` from us.
haproxy, nginx and pound all accept it and normalise the head to CRLF.

**This is almost certainly correct as it stands.**
[`Http1Head.malformed_first_line?/1`](../lib/alternera/proxy/streaming/http1_head.ex)
refuses bare-LF heads deliberately, and its moduledoc explains why: the
whole stack splits heads on `\r\n\r\n`, so an LF-only head would otherwise
never complete and the client would wait out the full head deadline for a
`400` it could have had immediately. RFC 9112 §2.2 only *permits* a
recipient to accept bare LF; it does not require it.

It is listed because it is a real interop difference — clients that three
other proxies serve get a `400` from us — and because the tag
`[alone-strict]` exists precisely so this does not get triaged as if it were
`[alone-lenient]`. Recorded, not to be fixed unless someone reports it.

**Waived 2026-08-27** at both doors, under the register's bar 2 (a recorded
decision with a named trigger), because a red that will not be acted on
teaches readers to skim the report. The waiver text carries WHAT STAYS OPEN
and REVISIT: a real client that works through nginx and breaks against us
turns this from a difference into a compatibility bug. Waived is not settled
— the case still runs, still reports, and the reason travels with it.

---

## N2 — The forward door routes absolute-form by its authority {#n2}

**Case:** `ours/absolute-form-foreign` (`GET http://elsewhere.example/x` +
`Host: a`) — a tied pass on `http-garden-forward`. We dial
`elsewhere.example:80` (and `502` because it does not resolve), haproxy
`400`s, nginx and pound forward to `a`. RFC 9112 §3.2.2: a proxy MUST use
the request-target's authority and ignore `Host`. Ours is the correct
behaviour; recorded so the difference from the reverse door is not
mistaken for one.

**2026-09-13 — the other half of the same sentence.** §3.2.2 does not stop
at "ignore": *"the proxy MUST ignore the received `Host` header field (if
any) and instead REPLACE it with the host information of the
request-target."* Routing implemented the ignore half from the start; the
replace half was missing, so the client's `Host` was relayed unreconciled.
That mattered because `upstream_request_line/4` rewrites the absolute-form
request line to origin-form before the send — once the authority leaves the
request line, `Host` is the only authority the origin sees, and on the
H1→H2 bridge it becomes `:authority`, which in H2 *is* the routing
authority. `H1PoolForwarder.reconcile_absolute_form_host/2` now replaces it
with the dialled authority on both forwarding paths.

This case itself is unchanged: `elsewhere.example` still does not resolve,
so the response is still `502` and the verdict still a tied pass. What does
change is the `Host` we emit for any absolute-form request whose authority
*does* resolve — and the garden compares emitted requests, so re-run
`http-garden-forward` after this lands rather than assuming the matrix is
untouched.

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

## N5 — `SETTINGS_MAX_CONCURRENT_STREAMS` is advertised, not enforced — WAIVED, REVISIT LATER {#n5}

**Decided 2026-08-24 (operator call): leave it unenforced, waive
`http2/5.1.2/1` at BOTH doors, and expect to revisit.** The waiver lives in
`@waived_cases` in
[`Conformance.H2specRunner`](../lib/alternera/conformance/h2spec_runner.ex)
and the reasoning is repeated at the code site that would implement it
(the note above `open_upstream_stream/4` in `H2HolderCodec`).

**Why not enforce.** Per-connection enforcement was implemented and reverted
the same day (2026-07-10): counting claimed entries diverges from the client's
own view of open streams under bridge timing, and it refused tens of thousands
of streams from the *compliant* load-test client at Overload.

**Why not simply stop advertising it — the option this plan originally
recommended, and the reason it was REJECTED.** h2spec does skip the case when
the value is absent; that much is true and verified in its source
(`http2/5_1_2_stream_concurrency.go`: `if !ok { return spec.ErrSkipped }`).
But the advertised value is not a decoration. It is the cooperative
backpressure signal `apply_stream_budget_update/2` broadcasts to every H2
connection when the per-tenant AIMD `StreamBudget` tightens, and clients pace
new-stream creation on it. The load-test client waits for our SETTINGS before
bursting *precisely because* not having the value once produced a
20k-instant-stream `REFUSED_STREAM` storm at scenario start — the incident is
written up in `load_test/support/http2_client.exs`
(`process_initial_settings/1`). Deleting the advertisement to make a test skip
would have traded a working throttle for a green tick.

**What actually limits concurrency today.** The per-tenant `StreamBudget`: an
H2 stream claims a slot before any upstream resource is allocated and is
refused with `RST_STREAM(REFUSED_STREAM)` on exhaustion; H1 claims against the
same budget, so a tenant cannot dodge its H2 cap by switching protocol. The
advertised number is the warning; the budget is the wall.

A stream the codec answers itself (a mock, a pipeline's answer, a cache hit)
claims no slot, so the budget is no wall for those. Since 2026-12-14 the
codec holds the locally answered streams a client leaves open to the tenant's
ceiling per connection (`local_answers_over_limit?/1` in `H2HolderCodec`):
the stream over it is answered, reset and charged to the reset allowance.
That is not the enforcement this case measures: forwarded streams are still
counted by the budget alone.

**What stays open.** A client spreading one connection's worth of promised
streams across many sockets stays inside the per-tenant budget while exceeding
the per-connection value we advertised — the promise-sum bypass.

**⚠️ Revisit when:** that bypass is exploited, or the accounting can track the
client's view exactly (+1 on a HEADERS that opens a stream, −1 when it ends —
our END_STREAM, or either side's RST_STREAM). Hot-path code: it cannot ship
without an Overload `http2` load run on both payload sizes, and if that run
shows refusals the proxy gets fixed, never the load-test client.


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
  `test/alternera/proxy/streaming/h2_frame_router_test.exs` (F20,
  F21), `h2_hpack_codec_pair_test.exs` (F17, F18),
  `h2_flow_control_test.exs` (F19), `h2_holder_codec_test.exs` and
  `h2_holder_codec_dispatch_test.exs` (F16, F22, F23),
  `bridge/header_translator_test.exs` (F22). F18's three byte strings are
  in its section; the others are the h2spec case descriptions.

* **Suite verification** needs docker and the proxy running with the
  reverse listener enabled (`ALTERNERA_REVERSE_PROXY_ENABLED=true`, TLS on `:8443`);
  each finding's "Verify with" selects only its sections. Run the full
  `h2spec-reverse` suite once at the end and compare with the baseline in
  [CONFORMANCE_TESTING.md](CONFORMANCE_TESTING.md) (147 / 110 / 36 / 1
  since F16–F18; it was 147 / 101 / 45 / 1 when these findings were
  written); the forward variant moves by exactly the same cases and is
  re-baselined at 147 / 106 / 40 / 1. **Both confirmed unchanged on
  2026-08-24** after the H1 pass. The expected count after each fix is
  the trajectory table in the H2 codec plan (since deleted).

* **The forward door codes its refusals separately.** Until candidate #21
  lands, `Http2Handler.goaway_error_code/1` answers `HTTP_1_1_REQUIRED`
  for every peek-stage error but invalid SETTINGS — so a router fix (F20,
  F21) that is green on the reverse door and still red on the forward
  door is that mapping, not the peek ignoring the frame.

* **Order that pays:** F16 then F22 — F16 (done) makes every refusal F22
  adds come out with the right code. F21 after F20, so the decoded PRIORITY
  frame lands in the interleave check. F23's idle half before its closed
  half.

* The per-tenant System Test tenant is the one the suites use
  (`TEST_TENANT_ID`); its uuid is in the tenants table, and the API key is
  `.system_test_api_key` at the repo root.

## F24 — The forward door's error responses claim `Connection: keep-alive`, then close — FIXED {#f24}

**Fixed 2026-11-15.** The audit the fix below asks for found no caller that
keeps the connection: all 27 calls of `ProxyHelpers.send_error_response`
in `HttpProxyServer` and `Connect` close the socket right after it, and so
do the six of `Connect.send_ssl_error_response/3` inside a CONNECT tunnel.
The `407` does not go through either: `Authenticator.build_auth_required_response/0`
builds it, already with `Connection: close`, and the door closes after it
too. So both writers now say `Connection: close`, and
`send_error_response`'s documentation says a caller that keeps the
connection must not use it. Pinned by `proxy_helpers_error_body_test.exs`
(both branches) and `forward_proxy_error_answers_test.exs` (the
head below, end to end). The rest of this entry is the finding as found.

**Found 2026-08-24**, while establishing [N7](#n7) — no conformance case
measures it, which is why it survived the H1 pass.

**Evidence.** The same malformed request head, byte for byte, at each door:

```
$ printf 'INVALID CONNECTION PREFACE\r\n\r\n' | nc 127.0.0.1 8888   # forward
HTTP/1.1 400 Bad Request
Content-Length: 0
Connection: keep-alive          <- and the socket is closed immediately after

$ printf 'INVALID CONNECTION PREFACE\r\n\r\n' | nc 127.0.0.1 8080   # reverse
HTTP/1.1 400 Bad Request
Content-Length: 0
Connection: close
```

**Where.**
[`ProxyHelpers.send_error_response/5`](../lib/alternera/proxy/proxy_helpers.ex#L206)
hardcodes `Connection: keep-alive` on **every** error it emits, in both
branches. Two forward-door callers then close the socket the very next line —
[`http_proxy_server.ex:1560`](../lib/alternera/proxy/http_proxy_server.ex#L1560)
(`{:error, :malformed_head}`) and
[`:1964`](../lib/alternera/proxy/http_proxy_server.ex#L1964) (the generic
parse-failure `400`) — as does the `431` head-bomb path beside them.
`ReverseProxy.Ingress` sends `Connection: close` for the same class of failure
([ingress.ex:643](../lib/alternera/reverse_proxy/ingress.ex#L643)).

RFC 9112 §9.6: a server that responds to a request it could not parse **ought
to** close, because it cannot reliably locate the next message boundary — and
§9.3 makes `Connection: close` the way that intent is signalled. We do the
right thing and then describe it wrongly.

**Severity: Low.** No desync — we DO close, so there is no second message to
disagree about. What it costs is a client that believes the header: it returns
the connection to its pool and spends a request discovering the socket is
dead. It is also a doors-disagree of exactly the shape
[F7](#f7)/[F11](#f11)/[F12](#f12) closed, and the parsed-view/wire divergence
the F3 principle names — we said one thing and did another.

**Fix.** Give `send_error_response/5` an explicit `Connection` choice rather
than a hardcoded one, and pass `close` from the paths that close. **Not a
blanket flip:** `407 Proxy Authentication Required` MUST keep the connection
alive so the client can retry with credentials, and the CONNECT and upstream
error paths have their own rules. Audit the call sites, do not change the
default underneath them.

**Verify with:** no conformance case covers it — the two `nc` invocations
above, plus a unit pin at each door.

---

## F25 — A malformed trailer section hangs instead of being refused — FIXED {#f25}

**Fixed 2026-08-24.** **Case:** `SMUG-CHUNK-LF-TRAILER`, red at both doors
since the suite was first run, and the last non-deliberate red the
HTTP/1.1 probes had.

```
POST / HTTP/1.1
Transfer-Encoding: chunked

5
hello
0
<bare LF>
```

`H1ChunkedDecoder`'s trailer phase knew two shapes: the buffer starts with
`\r\n` (no trailers, done) or contains `\r\n\r\n` (end of the trailer
section). A bare `LF` after the last chunk is neither, so the decoder
buffered it and asked for more bytes — and the client, which considers the
message complete, sends none. Nobody is wrong enough to break the
connection, so it sat there until the probe's own 5s timeout. The 16 KiB
`@max_trailer_bytes` cap never fired, because the whole problem is that
nothing further arrives.

**Why it is worth fixing even though it is RFC-MAY.** The verdict was
`TimedOut`, not a status code. A hang is the one answer a caller cannot
act on: a 400 tells the client its framing is wrong, a 200 tells it the
framing was accepted, and a timeout tells it nothing while holding a
connection and a worker for the duration. It is also reachable from the
**response** side — the same decoder reads upstream response bodies — where
the peer holding the connection open is an origin we do not control.

**The fix.** Decide as soon as the bytes cannot become a valid trailer
section, rather than waiting for a terminator that may never come. A
trailer field line starts with a `tchar` and ends with `\r\n`; the section
ends with an empty line; a bare CR or LF anywhere else is exactly the byte
one hop reads as a line ending and the next does not, so it is refused
rather than forwarded. `scan_trailer_section/1` returns `:ok` for "valid so
far, possibly incomplete" — a partial line, or a trailing `\r` whose `\n`
has not arrived, must not be an error or byte-at-a-time input would be
refused. Failures report `:malformed_trailer` (400 request-side, 502
response-side).

Obs-fold (a leading SP/HTAB continuation line) is refused with everything
else, per RFC 9112 §5.2's requirement that a proxy reject or replace it —
consistent with what [F3](#f3) already does for obs-fold in the head.

**Fell out of the same fix:** `SMUG-CHUNK-EXT-LF` (`5;\nhello`), the other
hang noted under [F11](#f11), was already answering 400 via the chunk-ext
grammar ([F1](#f1)) by the time this was measured.

**Verify with:**

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh http11probe-reverse \
  --cases "SMUG-CHUNK-LF-TRAILER SMUG-CHUNK-EXT-LF COMP-CHUNKED-TRAILER-VALID"
```

Green at both doors; `http11probe-reverse` went to **159 / 0 / 54** and
`http11probe-forward` to **158 / 1 / 54** (the one being [N4](#n4)).

---

## F26 — The chunk-size line cap was enforced on only one branch — FIXED {#f26}

**Fixed 2026-08-24.** **Case:** `MAL-CHUNK-EXT-64K` — which is how this was
found, and the way it presented is the point.

The case sends a 64 KB chunk extension. It passed at both doors all day, then
after a server restart the forward door answered **200** where it had answered
**400** an hour earlier on the same build — while the reverse door still
answered 400. Nothing had changed in the code path. What changed was **where
the socket reads happened to split**.

`H1ChunkedDecoder` caps a chunk-size line at `@max_size_line_bytes` (4 KiB),
but the check lived only on the `:nomatch` branch — the one taken while the
line is *still arriving*:

```elixir
case :binary.match(full, "\r\n") do
  :nomatch when byte_size(full) > @max_size_line_bytes -> {:error, …}   # capped
  :nomatch -> …buffer and ask for more…
  {pos, 2} -> …parse the line, NO length check…                          # not capped
end
```

So a peer that put the whole line **and** its CRLF in one write skipped the
cap entirely. Verified against the live proxy: `5` followed by 20 000
repetitions of `;a=b` — 80 KB of *syntactically valid* extensions — returned
`{:done, …}` and was forwarded. Split across two feeds, the identical bytes
returned `{:error, :chunk_size_line_too_long}`.

**This is the [F12](#f12) shape exactly** — a limit measured on the wrong side
of a branch, enforced only where the data was incomplete — and it is the
second time that shape has appeared in this codebase. Worth remembering as a
class: when a limit lives inside a "need more bytes" branch, ask what happens
when the bytes all arrive at once.

**Not caused by the chunk-ext grammar** ([F1](#f1)'s reversal, the same day):
the previous `validate_chunk_ext/1` only looked for control characters, so it
accepted the 80 KB run too. The bug predates both, and the only reason it
surfaced now is that a suite finally flapped on it.

**Severity: Low-Medium.** The bypass is bounded by how much arrives in one
read (typically a socket buffer, not unbounded), so it is not a memory
exhaustion — it is a documented limit that silently did not hold, and an
attacker chooses the write pattern.

**The wider lesson for the suites.** A conformance case whose verdict depends
on packetisation is worse than a red one: it passes in CI and fails in
production, or the reverse, and a diff between two runs blames whatever
changed in between. Both doors now refuse deterministically, and
`MAL-CHUNK-EXT-64K` left the forward suite's `differs-from-reverse` set as a
result.

**Verify with:**

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh http11probe-forward --cases "MAL-CHUNK-EXT-64K"
```

Unit pin: "caps the chunk-size line whether or not the CRLF arrives with it"
in `h1_chunked_decoder_test.exs`, which asserts BOTH split shapes.

---

## F28 — No post-quantum key exchange, and the label that hid it — FIXED {#f28}

**Case:** `fs/FS_KEMs` — `LOW: No KEMs offered`. Red on **both** testssl
suites since the first baseline (2026-08-22), and labelled `[scanner]`
there — "testssl is wrong". **The label was wrong; testssl is right.**

**Measured 2026-08-24, on the same box:**

| | host BEAM | container BEAM (the proxy) |
|---|---|---|
| `erlang:system_info(otp_release)` | 29 | 29 |
| `ssl` application | 11.7.3 | 11.7.3 |
| `crypto:info_lib()` | OpenSSL **3.5.6** | OpenSSL **3.0.20** |
| `proplists:get_value(kems, crypto:supports())` | `[mlkem512, mlkem768, mlkem1024]` | `[]` |
| `ssl:groups(:default)` | starts `x25519mlkem768` | **no ML-KEM entry** |

A live handshake against `:8888` pinned to
`supported_groups: [:x25519mlkem768]` is refused with
`insufficient_security`; the same handshake against a standalone OTP
server on the host succeeds. So the deployed proxy offers no hybrid PQ
key exchange, on either listener, and testssl's probe reports exactly
that.

**How the wrong label happened, because the mechanism matters more than
the case.** The original disproof was an OTP handshake pinned to
`x25519mlkem768` that "completes" — run from a host shell, against a host
BEAM. Every version string a developer would think to compare (OTP
release, `ssl` vsn, even the OpenSSL *date*, `7 Apr 2026` in both) matches
between host and container; the only thing that differs is the linked
`libcrypto` major, and `ssl:groups(:default)` is computed from what
`crypto` reports at runtime. The second "confirmation" — testssl's own
client simulations negotiating `X25519MLKEM768` — was misread: those lines
name protocol and cipher suite (`TLSv1.3 TLS_AES_128_GCM_SHA256`), never a
group, so they could not have said what they were quoted as saying.

**Fix: the base image, bookworm → trixie.** No application code is
involved — neither listener passes `supported_groups`, so both inherit
whatever the runtime supports. All three images move together
(`Dockerfile` `DEBIAN_VERSION`, `Dockerfile.dev`, `Dockerfile.ci`);
builder and runner must match, because the release links the *runner*
image's libcrypto at run time. Two packages do not exist on trixie and
were dealt with:

* `libncurses5` → `libncurses6` in the release runner stage (trixie ships
  ncurses 6 only).
* `watchman`, in the dev image, is **dropped**. Nothing needed it —
  Phoenix's `file_system` watches through `inotify-tools` on Linux, which
  is installed.

Verified by building `Dockerfile.dev` on trixie (2026-08-24): OpenSSL
3.5.6, `kems=[mlkem512, mlkem768, mlkem1024]`, `x25519mlkem768` first in
`ssl:groups(:default)`, and the rest of the toolchain intact —
docker-ce-cli 29.7.2 and compose v5.5.0 from Docker's trixie suite,
Elixir 1.20.2/OTP 29, `inotifywait`, `python3`, `ping`, `git`, `psql`.

**The case stays red on any instance until that instance rebuilds its
image**, which is the honest reading: the running proxy offers what its
own libcrypto supports, and a Dockerfile edit changes nothing until it is
built and restarted.

**Rebuilt and verified 2026-08-24 on this box — and the case is still
red, for the opposite reason.** The proxy now offers hybrid ML-KEM and
*prefers* it:

* inside the container, `:ssl.connect/4` pinned to
  `supported_groups: [:x25519mlkem768]` completes against `:8888` (the
  same probe was refused with `insufficient_security` before the rebuild);
* from the host, `openssl s_client -connect …:8888` reports
  `Negotiated TLS1.3 group: X25519MLKEM768` **without** `-groups` — it is
  what the listener picks by default.

testssl 3.2.4 nonetheless reports `No KEMs offered` — **waived as
[N10](#n10)**, which carries the full mechanism. In short: a blind
spot in the probe's design, not an old scanner binary — an earlier
version of this entry blamed testssl's bundled OpenSSL 1.0.2 and was
wrong: the tool ships a genuine `X25519MLKEM768` key share
(`etc/tls_data.txt`, `TLS13_PUBLIC_KEY_SHARES[4588]`, alongside 512–514,
4587, 4589 and 25497), and it does not use that binary for TLS 1.3 work
anyway — it has its own socket implementation, which is how the same scan
detects X448 and the `brainpoolP*tls13` curves that 1.0.2 cannot do.

The actual chain, all of it read from the 3.2.4 source or measured
against our listener:

1. `X25519MLKEM768` (`11,ec`) **is** in the `curves_hex` list the FS
   section offers, so the group is advertised in `supported_groups`.
2. But the ClientHello only carries a key share for a group numbered
   `> 256` when that group is **first** in `supported_groups` — testssl
   skips the big shares otherwise, to keep the hello small:
   `[[ $i -gt 12 ]] && [[ $group -gt 256 ]] && continue`.
3. The curve loop offers **every not-yet-detected curve at once**, in the
   fixed order of `curves_hex`, which begins with legacy `sect163k1`,
   `sect163r1`, … Our listener supports none of those, so they are never
   marked found and never leave the list — an ML-KEM group is therefore
   **never first**, and an ML-KEM key share is never sent.
4. Offered only a classical key share, our server picks a group it has a
   share for rather than demanding a better one with a
   HelloRetryRequest. Measured with `openssl s_client -msg`:
   `-groups X25519:X25519MLKEM768` → exactly **one** ClientHello (no HRR)
   and a **122-byte** ServerHello (a 32-byte X25519 share);
   `-groups X25519MLKEM768:X25519` → a **1210-byte** ServerHello (the
   1088-byte ML-KEM ciphertext). Same server, same groups offered — only
   the key share differs.
5. So `Server Temp Key` never names an ML-KEM group, `supported_curve[]`
   for that entry is never set, `kems_offered` stays empty, and the
   finding is emitted.

The probe would work against a server that answers with HRR to get the
group it prefers. Avoiding HRR is the better behaviour — it saves a round
trip, and the client that sent no ML-KEM share asked for what it got — so
this is testssl's blind spot to fix, not ours. `FS_KEMs` is labelled
`[scanner]`.

**Read that sequence before touching the label.** The same case wore the
same `[scanner]` label from 2026-08-22 while the gap was real, because the
disproof had been measured on the wrong runtime. The label is not wrong
because a label is a bad idea; it was wrong because the evidence was.
What makes it right today is that both proofs were taken against the
process the scanner is scanning. Re-check when the pinned image moves —
if testssl gains a modern openssl, this case turns green and the label
becomes a lie again, in the other direction.

**Severity: low, and worth stating why.** Nothing is broken or weakened —
X25519 and the P-curves are unaffected, and no current client requires a
PQ KEM. What it costs is store-now-decrypt-later resistance, which is the
whole point of shipping hybrid ML-KEM. Left visible as a red case.

## F27 — Static ECDH suites offered against the certificate's `keyUsage` — FIXED {#f27}

**Case:** `serverDefaults/cert_keyUsage` — `HIGH: Certificate incorrectly
used for key agreement: 'Digital Signature'`. Appeared on `testssl-ingress`
the moment the secure ingress started serving the front's Let's Encrypt
certificate (2026-08-24, run `190415`); never seen with the generated
RSA certificate.

**What happened:** OTP 29's default cipher-suite list for a server contains
`TLS_ECDH_ECDSA_WITH_AES_{128,256}_GCM_SHA{256,384}` and the `ECDH_RSA`
pair — RFC 4492 **static** ECDH, where the certificate's key is the
key-agreement key. Two things follow. There is no forward secrecy. And the
certificate must permit it: RFC 5280 `keyUsage: keyAgreement`. A public-CA
EC leaf carries `digitalSignature` only (Let's Encrypt's does, verified with
`openssl x509 -ext keyUsage`), so a negotiated `ECDH_ECDSA` suite uses the
certificate contrary to its own critical extension. testssl offers those
suites, the listener accepted one, and the grade followed.

**Why it was invisible:** static `ECDH_ECDSA`/`ECDH_RSA` need an EC
certificate key. Every certificate either listener had served until then
was RSA-2048 (generated endpoint cert, tenant CAs, the reverse fixture's
leaf), so the suites were advertised but never negotiable. Both listeners
inherit the same OTP default, so the reverse listener has the same latent
behaviour with an EC site certificate.

**Fix:** `SSL.TLSConfig.server_cipher_suites/0` — OTP's default list minus
the static-ECDH key exchanges, in OTP's order — passed as `ciphers:` by the
secure ingress and by `ReverseProxy.Listener.continue_handshake/4`. Nothing
else in the list changes (all AEAD, all ECDHE/DHE). The MITM inner legs
keep OTP's defaults: they serve RSA leaves minted from the tenant CA, so
the suites are unreachable there. Test:
`test/unit/ssl/tls_config_server_cipher_suites_test.exs`.

**Sibling finding, same run, not a defect:** `serverDefaults/cert_trust —
certificate does not match supplied URI`. The runner scanned `localhost`
while the certificate says `proxy.example.com`. `TESTSSL_SCAN_HOSTNAME` now
names the scan target (SNI and every name check; the address still comes
from `--ip`), and with a CA-issued endpoint certificate the runner passes
no `--add-ca` and does not apply [N8](#n8) — the chain is then judged
against testssl's own bundles, as it should be.

## N7 — `http2/3.5/2` cannot be green at the forward door — WAIVED {#n7}

**Case:** `http2/3.5/2` "Sends invalid connection preface". Red on
`h2spec-forward`, green on `h2spec-reverse`, and the last
`differs-from-reverse` entry on the forward baseline.

**What h2spec actually sends** (captured 2026-08-24 by pointing h2spec at a
logging TCP listener — do not take this from the case title):

```
INVALID CONNECTION PREFACE\r\n\r\n
```

No `PRI`, no version token, nothing that says the client meant HTTP/2. h2spec
accepts either `GOAWAY(PROTOCOL_ERROR)` **or a closed connection**.

**Why the two doors differ.** Not, as this file and the plan both said at
first, because the reverse door answers a GOAWAY — it does not.

| door | what happens | h2spec sees |
|---|---|---|
| reverse (`:8443`, TLS + ALPN `h2`) | ALPN already declared HTTP/2, so `Ingress.read_h2_preface/1` fails and closes having sent **zero bytes** ([ingress.ex:108](../lib/alternera/reverse_proxy/ingress.ex#L108)) | "Connection closed" → **pass** |
| forward (`:8888`, plain h2c) | no preface, so `identify_protocol/1` correctly falls through to `:http1`, which answers **`400 Bad Request`** and closes | 71 bytes it parses as a frame header, then EOF → `unexpected EOF` → **fail** |

On plain h2c the preface **is** the protocol detection:
`identify_protocol/1` picks `:http2_cleartext` only when
`H2PrefaceDetector.detect/1` says `:preface_present`, i.e. a fully valid
preface. Anything else is an HTTP/1.1 request as far as the door can tell —
and answering a malformed request head with `400` is precisely what
[F10](#f10) asked for. Making this case green would mean suppressing that
`400` for every unparseable request head, at every door, to satisfy one case.

**Decision (2026-08-24): waived, not fixed and not left red.** It is
`@waived_cases` in
[`H2specRunner`](../lib/alternera/conformance/h2spec_runner.ex), which
turns it into a `skip` carrying this reason — so the suite keeps all 147 cases
and stays comparable with the reverse baseline, the reason travels in the
report, and the run status stops presenting a settled decision as a
regression. **Waived on the forward suite only**: the reverse listener has
ALPN and genuinely passes, and blinding the one door that can see the case
would be the real loss. Pinned by `h2spec_runner_test.exs`
("the REVERSE suite waives nothing").

⚠️ A waiver is not the register's normal answer to a deliberate red — the two
chunk-extension cases are still left failing on purpose, because each is a
behaviour we might yet change. This one is different: it is red because two
CORRECT behaviours meet, and no change on our side makes it green without
making the proxy worse. N1, N4 and N6 were on that list until 2026-08-27 and
are now waived — N4 and N6 as permanent facts (bar 1), N1 as a decision with
a written trigger (bar 2).

---

## N8 — `testssl-ingress` `cert_chain_of_trust` fails inside the scanner, not the listener — WAIVED {#n8}

**Case:** `serverDefaults/cert_chain_of_trust` — `CRITICAL: failed (chain
incomplete)`. Red on `testssl-ingress` in every run since 2026-08-24 (08:34,
13:51); green in the 2026-08-22 baseline. `testssl-reverse` is green.

**What the runner does:** `testssl-ingress` cannot install a certificate per
run — the endpoint certificate is minted at boot by
`SSL.EndpointCertificateProvisioner` — so it reads the served certificate off
the listener in preflight and hands that same certificate to testssl as the
trust anchor (`--add-ca`). Tautological by design (a decision recorded in
the testssl plan, since deleted): the point was to turn a permanent, meaningless CRITICAL into a green so
the certificate checks that DO carry information stay visible.

**What actually happens (reproduced 2026-08-24):**

* The anchor written to the work dir and the certificate `:8888` serves are
  byte-identical — SHA-256 `14AA30BA…D8D15A3`, `CN=localhost, O=Alternera`,
  self-signed, `CA:FALSE`, one certificate on the wire.
* Host `openssl verify -CAfile anchor.pem served.pem` → `OK`.
* Inside the scanner's container, with testssl's own environment
  (`SSL_CERT_DIR=/dev/null`) and its bundled binary
  `/home/testssl/bin/openssl.Linux.x86_64` = **OpenSSL 1.0.2-bad**:
  `verify -purpose sslserver -CAfile anchor.pem served.pem` →
  `error 20 at 0 depth lookup: unable to get local issuer certificate`.
  The image's system OpenSSL 3.3.7 on the same two files → `OK`.
* `determine_trust()` in testssl 3.2.4 runs exactly that command per CA
  bundle and maps error 20 to "chain incomplete".

OpenSSL 1.0.2 does not accept a certificate without `CA:TRUE` as a trust
anchor; OpenSSL ≥ 1.1 does. The anchor IS the served certificate, so nothing
the listener does changes the outcome.

**Why it was green on 2026-08-22** is not established: no report from that
day survives under `conformance/reports/`, the runner has not changed in a
way that touches the anchor, and `ghcr.io/testssl/testssl.sh:3.2` is a
moving tag. An image rebuild swapping the bundled OpenSSL is the likely
explanation and is unproven.

**Rejected:** `--openssl /usr/bin/openssl` (would change every
legacy-protocol probe in the matrix — the bundled 1.0.2 is there precisely
because it still speaks SSLv2/3 and the export ciphers); dropping `--add-ca`
on the ingress (same red, less information); minting the endpoint leaf with
`CA:TRUE` (wrong on its face).

**Waived** on `testssl-ingress` only, under bar 1: the case cannot be green
without a different scanner — **and only while the served certificate is
self-signed.** The runner checks that: with a CA-issued endpoint
certificate (`SECURE_INGRESS_CERTFILE`, e.g. the front's Let's Encrypt
cert) it passes no `--add-ca` and does not apply this waiver, so the chain
check is live against testssl's bundles (see [F27](#f27) for the run that
first exercised this). `testssl-reverse` trusts a real two-level CA
and its chain check is the meaningful one — it proves the listener serves the
intermediate it was given — so it is deliberately not waived there. If the
ingress case ever turns green on its own, the pinned image moved; re-check
`FS_KEMs` in the same run.


## N10 — `FS_KEMs` cannot see the ML-KEM we offer — WAIVED {#n10}

**Case:** `fs/FS_KEMs` — `LOW: No KEMs offered`, on both testssl suites.
Red since the first baseline. It was a **real** finding until 2026-08-24
([F28](#f28)): the container's OpenSSL 3.0 had no ML-KEM at all. Since the
images moved to trixie, both listeners offer `X25519MLKEM768` and pick it
by default — and the case is still red, now for a reason that is entirely
the probe's.

**Not "the scanner is too old".** That was this entry's first explanation
and it was wrong. testssl 3.2.4 ships a genuine X25519MLKEM768 key share
(`etc/tls_data.txt`, `TLS13_PUBLIC_KEY_SHARES[4588]`, alongside 512–514,
4587, 4589, 25497), and it does not use its bundled OpenSSL 1.0.2 for
TLS 1.3 at all — it has its own socket implementation, which is how the
same scan detects X448 and the `brainpoolP*tls13` curves that 1.0.2
cannot do.

**What actually happens**, read from the 3.2.4 source and measured
against the listener:

1. `X25519MLKEM768` (`11,ec`) **is** offered in `supported_groups` — it is
   in the FS section's `curves_hex` list.
2. A key share for a group numbered `> 256` goes into the ClientHello only
   when that group is **first** in `supported_groups` — the big shares are
   skipped otherwise, to keep the hello small:
   `[[ $i -gt 12 ]] && [[ $group -gt 256 ]] && continue`.
3. The curve loop offers **every not-yet-detected curve at once**, in the
   fixed order of `curves_hex`, which begins with legacy `sect163k1`,
   `sect163r1`, … We support none of those, so they are never marked found
   and never leave the list. An ML-KEM group is therefore never first, and
   its key share is never sent.
4. Given only a classical key share, we select a group we have a share for
   rather than demanding a better one with a HelloRetryRequest. Measured
   with `openssl s_client -msg` against `:8888`:

   | `-groups` | ClientHellos | ServerHello | group used |
   |---|---|---|---|
   | `X25519:X25519MLKEM768` | 1 (no HRR) | 122 B (32-byte X25519 share) | X25519 |
   | `X25519MLKEM768:X25519` | 1 | 1210 B (1088-byte ML-KEM ciphertext) | X25519MLKEM768 |

   Same server, same groups advertised — only the key share differs.
5. So `Server Temp Key` never names an ML-KEM group, `kems_offered` stays
   empty, and the finding is emitted.

**Why waived rather than left red (bar 1).** The only way to make this
case green is to answer a classical key share with a HelloRetryRequest
demanding ML-KEM: an extra round trip on every handshake from every client
that did not offer one, paid to satisfy one probe's blind spot. Avoiding
HRR is the better behaviour, and the client that sent no ML-KEM share got
the group it asked for. Waived on **both** testssl suites — unlike
[N8](#n8), which is ingress-only — because both listeners inherit the same
runtime group list and neither is visible to this probe.

**REVISIT** if testssl learns to send the ML-KEM share when the group is
not first. The case would then go green on its own and the waiver would
become a lie; that is also the signal that the tool caught up.

## N9 — Autobahn `6.1.2` is the echo fixture closing, not the relay — WAIVED {#n9}

**Case:** `6.1.2` — *"Send fragmented text message, 3 fragments each of
length 0"* — `behavior FAILED | close FAILED | remote code 1008`. Red on
`autobahn-server` in every run (2026-08-24 08:01, 13:20, 17:40 — the last is
run `fceb7713`, 516 / 1 / 0, "unchanged"). `autobahn-client` is green.

**What the tool sends:** one TEXT frame with `fin=0` and an empty payload,
then two empty CONTINUATION frames (the second final), then CLOSE. The
per-case report (`reports/reactiveproxy_case_6_1_2.json`) records
`txFrameStats {"1": 1, "0": 2, "8": 1}` and expects an empty message echoed
back with a 1000 close.

**What came back:** `rxFrameStats {"8": 1}` — a single CLOSE frame,
`remoteCloseCode 1008`, no reason text. Autobahn scores that "the
connection was failed by the wrong endpoint".

**Who sent the 1008:** the echo peer behind the relay,
`Conformance.EchoWsUpstream`, is served by Bandit 1.12.4, and Bandit
refuses the middle frame unconditionally —
`deps/bandit/lib/bandit/websocket/connection.ex`:

```elixir
%Frame.Continuation{fin: false} = frame ->
  if frame_size == 0 do
    do_error(1008, "Received zero byte non-fin continuation frame", socket, connection)
```

A fragment-flood guard: RFC 6455 §5.4 permits zero-length fragments, but a
peer that streams them forever costs a frame parse each for no message
progress, and Bandit chooses to close. The relay forwarded all three frames
to Bandit verbatim and Bandit's close back to the fuzzer, which is precisely
what the wire shows and precisely what a proxy should do. Every neighbouring
case is green — `6.1.1`, `6.1.3` and all twenty of the `5.*` fragmentation
cases — so the relay's fragment handling is measured, and passes.

**Why waive rather than leave red:** bar 2 in `Conformance.Waivers` — a
decision with a named trigger. The behaviour is the fixture's, the relay
cannot make it green without altering frames, and a permanent red on the one
WebSocket suite was training readers to skip the matrix. Waived on
`autobahn-server` only: `autobahn-client` tests our client role against
Autobahn's own server and no Bandit sits in that path, so a red `6.1.2` there
would be ours.

**Reopens if** the fixture moves off Bandit or Bandit drops the guard — then
the case measures the relay again and the waiver must go. Note the previous
`EchoWsHandler` moduledoc claimed "Bandit's own Autobahn run of exactly this
handler is green"; with an unconditional 1008 branch that cannot be true for
`6.1.2` (Bandit's suite must exclude it), and the doc now says so.

## N6 — We refuse a trailing space in a chunk-size line, alone — WAIVED {#n6}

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
right. Keep the refusal.

**Waived 2026-08-27** at both doors under bar 1: green here is reachable only
by failing the normative suite, so no change on our side makes it green
without making the proxy worse. A permanent fact, not a decision — if this
case ever flips to a pass, the chunked decoder got looser and the report
should say so loudly.

---

## F29 — The garden's references run with an empty `/tools`, and the invalid run is still recorded — FIXED {#f29}

**Measured 2026-08-25** by the scheduled `http-garden-reverse` run
(`conformance_http-garden-reverse_20260825_052004.json`, 38 / 15). **Both
halves are defects: the run was invalid, and nothing said so.**

**The references had no backend.** Every garden transducer image forks its
own echo before exec'ing the proxy — `images/haproxy/start.sh` is
`python3 /tools/echo_server.py 127.0.0.1 "$((0xdafe))" &` — and `/tools`
is the compose bind `./tools:/tools`. In this run that echo never started,
so all three references proxied to a dead backend for five minutes:
nginx answered `502 Bad Gateway` to every payload, pound `503 Service
Unavailable`, haproxy nothing at all. The report says the same thing three
ways: `canary_failures` holds **all 53 cases**, each naming
`haproxy,nginx_proxy,pound`; `reference_disagreements` is **0**; and
`quirks_degraded` shows all five quirk probes degraded for all three
references with `Unexpected number of responses from haproxy: 0`.

**Why the bind is empty.** The suite runs inside the app container, where
the checkout is `/app/conformance/vendor/http-garden`. `with_compose/4`
hands that container-side path straight to
`docker compose --project-directory` and `-f`, but the daemon is the
HOST's, so it resolves the relative `./tools` against the host filesystem.
There is no project at `/app` on the host, so docker created the missing
bind source as an empty directory and mounted that. It is still there:

```
$ ls -la /app
drwxr-xr-x 3 root root 4096 Aug 24 06:16 conformance
$ ls /app/conformance/vendor/http-garden/tools   # empty — mtime 05:20, the run
```

The standalone echo container is unaffected because `with_echo/4` builds
its `-v` through `Conformance.docker_mount_path/1`, which rewrites `/app/…`
via `HOST_PROJECT_DIR` (`/home/deploy/alternera` in this container).
The compose path is simply missing the same translation — which is also
why OUR side of the run looked healthy: we reached the echo container, the
references could not reach theirs.

**Confirmed by exclusion, 2026-08-25:** the same three services started
from the HOST checkout answer `200` immediately (`haproxy` 172.19.0.2,
`nginx_proxy`, `pound`), with the bind resolving to
`/home/deploy/alternera/conformance/vendor/http-garden/tools`. The
images and the configuration are fine; the project directory is the only
difference between a valid run and this one.

**The second half: no validity gate.** 53 of 53 canary failures on every
reference, and zero reference disagreements, is not a measurement — it is a
broken fixture. `testssl` has `TestsslReport.validity_problems/1` for
exactly this and reports an ERROR rather than a matrix; the garden has no
equivalent, so this run was stored as `completed` and will diff against the
real 51 / 2 baseline as though thirteen cases regressed overnight. A run
where every case canary-failed on every reference should be an error.

**Fixed 2026-08-25, both halves.**

*The paths.* `compose/2` now passes `Conformance.docker_mount_path(garden_dir)`
to `--project-directory` while `-f` keeps the container-side path. They are
read by different machines and must not be the same string: the CLI reads
the compose FILE in its own filesystem, and the project directory is the
base every relative bind is resolved against before being sent to the
daemon. Verified on this host — `docker compose --project-directory
/definitely/not/here -f docker-compose.yml config haproxy` resolves the
bind to `/definitely/not/here/tools` without the directory existing
locally, which is exactly the property the fix relies on. On a native
checkout `docker_mount_path/1` is the identity (no `HOST_PROJECT_DIR`), so
dev runs are unchanged.

*The gate.* `HttpGardenReport.validity_problems/2` names every reference
whose canary failed on EVERY case it was asked about, and the runner turns
a non-empty list into an error instead of a matrix. The rule is
deliberately narrow: one poisoned case is a finding about that payload and
stays in the matrix, and OUR canary failing is the `fail [poisoned]`
verdict, which is a result. Replayed against the stored documents, it
rejects the 05:20 run naming all three references and passes the healthy
2026-08-24 17:25 one.

**Verified live the same day.** `http-garden-reverse` re-run from the
Observatory at 08:03 UTC, on the same host and the same tenant that
produced the invalid 05:20 run: **51 / 2, zero canary failures**, and the
two reds are the two deliberate ones — [N6](#n6)
(`ours/trailing-space-chunk-size`) and [N1](#n1)
(`trophy/16-bare-lf-head`). `reference_disagreements` is back to 30 and the
references report real quirks again (haproxy
`allows-missing-host-header: true`, `removed-headers: ["connection"]`)
where four hours earlier every probe had been degraded. **This is the
first valid garden matrix this host has produced**, and it lands on the
documented baseline exactly — the 38 / 15 was the broken fixture, not a
regression, as the triage said. One quirk probe (`pound` `added-headers`)
is still degraded; that is per-probe noise, not the wholesale collapse.

---

## F30 — The forward garden's echo needs host port 80, which the host's web server owns — FIXED {#f30}

**Measured 2026-08-25**, `http-garden-forward`, run 05:25:49Z — an error,
not a matrix:

```
could not start the garden echo container on 127.0.0.1:80: …
failed to bind host port 127.0.0.1:80/tcp: address already in use
```

The leftover `conformance-garden-echo` container is still on disk in
`Created` state with `{"56062/tcp":[{"HostIp":"127.0.0.1","HostPort":"80"}]}`.

Port 80 on this host belongs to **caddy** (pid 897, running since
2026-03-01) — the front that also terminates the operator hostname and supplies
the ingress its certificate, so it is not going away. It binds `*:80`, i.e.
the wildcard address, so publishing the echo on another loopback alias
(127.0.0.5, the address the forward door resolves `a` to) does not dodge
it either.

**Port 80 is not a knob, by design.** The forward corpus is upstream's
trophy list and says `Host: a` with no port, so the proxy dials `a:80`
(`@forward_echo_host_port 80`, and the comment at
`http_garden_runner.ex:97` saying exactly this). Giving `a` a port would
change the bytes the door is being measured on, which is the one thing
this suite must not do.

So **`http-garden-forward` cannot run on a host that serves port 80** — as
first recorded. Note that the earlier `http-garden-forward` errors on
2026-08-24 were a different cause (no checkout — `http_garden_prepare.sh`
had not been run).

**Fixed 2026-08-27, in two steps.**

*Unblocked* by giving caddy an explicit `bind 192.0.2.10` on both site
blocks, so it stops holding the wildcard `*:80` and loopback:80 comes free.
That produced the door's first matrix on this host: **51 passed / 2 failed
/ 0 skipped**, identical to `http-garden-reverse` — the two reds are the
deliberate `[alone-strict]` refusals (N1 `trophy/16-bare-lf-head`, N6
`ours/trailing-space-chunk-size`), where every reference forwards and we
refuse.

*Then made structural*, because "the operator must keep port 80 free" is a
prerequisite no other suite imposes and the next host will hit it again.
The port is fixed by the corpus; the ADDRESS in front of it is not. The
echo now runs on a bridge of its own (`conformance-garden-echo-net`,
created by the runner on first use) at `172.31.244.10` and listens on 80
**inside its own namespace**, publishing nothing — the proxy runs in the
host namespace and routes to the bridge like any container. `/etc/hosts`
maps `a → 172.31.244.10`, and `@forward_echo_ip` must agree with it.

Two traps found while doing it, both recorded in
`docs/CONFORMANCE_TESTING.md`: a host-network container **copies** the
host's `/etc/hosts` at creation (so the app container must be recreated
after the edit — a host-side edit alone changes nothing), and setting
`extra_hosts:` to avoid that recreate is a false friend: it switches
docker from copying to generating, which drops the machine's own hostname
and the `http11probe` origin with it.

**What the bridge costs: macOS.** A Mac's docker runs in a VM and macOS
has no route into its bridge networks, so the proxy cannot dial
`172.31.244.10` there, under Colima or Docker Desktop (measured
2026-10-22). The forward garden runs on a Linux host only; the loopback
placement it replaced ran on a Mac with Docker Desktop, whose privileged
helper could bind `127.0.0.1:80`. See "On macOS with Colima" in
`docs/CONFORMANCE_TESTING.md`.

---

## F31 — `testssl-reverse`'s site fixture ignores the scanned hostname — FIXED {#f31}

**Measured 2026-08-25**, `testssl-reverse`, run 05:17:30Z — error after
eight seconds, `testssl wrote a report with no findings (exit 245)`, and
the log says:

```
Start 2026-08-25 05:17:35  -->> 172.17.0.1:8443 (proxy.example.com) <<--
172.17.0.1:8443 doesn't seem to be a TLS/SSL enabled server
```

The listener was up the whole time (`ss` shows `beam.smp` on
`0.0.0.0:8443`). What changed is the NAME: this is the first reverse scan
to be pointed at an operator hostname. Every earlier run scanned
`localhost:8443` and completed (155 / 5 on 2026-08-24); the scheduled run
scans `proxy.example.com`, taken from `TESTSSL_SCAN_HOSTNAME`
(`testssl_runner.ex:269`).

The fixture did not follow. `reverse_fixtures/4` creates its site and its
CA-signed certificate for `hostnames/0`, which is hardcoded to
`["localhost", "host.docker.internal"]` (`testssl_runner.ex:677`). SNI
`proxy.example.com` therefore matches no reverse site, and the reverse listener
answers unknown SNI with `handshake_cancel` and serves no certificate — the
026 wire contract, working as specified. On the wire that is
indistinguishable from a plaintext port, so testssl concludes there is no
TLS server and writes an empty report.

**It reproduced the same day at 15:50 UTC**, byte for byte — same target,
same eight-second failure, same log line — which is what turned it from a
one-off into a fix.

**Fixed 2026-08-25.** `fixture_hostnames/1` puts `scan_hostname(opts)`
FIRST, ahead of `localhost` and `host.docker.internal`, and both the site
and the CA-signed certificate are created from it. First place is load
bearing twice over: `Fixtures.generate_ca_signed_cert/1` makes
`hd(hostnames)` the leaf's CN and the rest SANs, so the certificate is now
named for the endpoint actually being scanned, and testssl's name checks
grade the listener instead of the runner's choice of name. `Enum.uniq/1`
keeps the default run (`localhost`) exactly as it was.

**Confirmed against the listener, 2026-08-25:** an `openssl s_client` to
`127.0.0.1:8443` with any SNI the SiteCache does not know returns
`tlsv1 alert user cancelled` (alert 90) and no peer certificate — the
reverse door's unknown-SNI contract, and precisely the shape testssl
reports as "doesn't seem to be a TLS/SSL enabled server". The failure was
never about TLS being off.

---

## F32 — A leftover Autobahn fuzzingserver keeps port 9001 and blocks every later run — FIXED {#f32}

**Measured 2026-08-25**, `autobahn-client`, run 05:15:47Z — refused in
0.3 s, with the runner's own diagnosis:

```
127.0.0.1:9001 is already in use — a leftover fuzzingserver container?
(docker ps), or set CONFORMANCE_FUZZINGSERVER_PORT
```

The guess is right. `docker ps` shows
`alternera-autobahn-fuzzingserver-11-20260824_175547-14402`
(`crossbario/autobahn-testsuite:25.10.1`) **up for twelve hours**, still
publishing `127.0.0.1:9001`, left behind by the 2026-08-24 17:55 run.

So the port precondition is doing its job; what is missing is the reaping.
A run that is killed rather than finished leaves its container behind — the
same class of leak as the `testssl-reverse` error at 2026-08-24 17:57
("reverse-site create failed (a leaked `["localhost", "host.docker.internal"]`
site…)"), and restarts are the usual cause. The container name carries the
run's own timestamp and pid, so a pre-run sweep of
`alternera-autobahn-fuzzingserver-*` that does not belong to the current run is
enough to make the suite self-healing.

Until it was fixed, one WebSocket direction was simply unmeasured — the
client half is the only suite that covers what the relay does when WE are
the client.

**Fixed 2026-08-25.** `claim_port/3` reaps the leftovers and re-checks the
port instead of handing the operator a docker command: on a port-in-use it
lists `alternera-autobahn-fuzzingserver-*` containers, drops any whose name
carries THIS run's stamp, removes the rest and waits for the port. The
stamp is the guard rather than an age precisely because it can only ever
match a different run's containers. The blocking container itself was
removed by hand the same day, so the next scheduled run starts clean.

---

## F33 — `h2spec-forward` diffs against a stale baseline, forever — FIXED {#f33}

**Made visible 2026-08-25.** The forward run's `observations.reverse_baseline`
names `conformance_h2spec_20260824_065622.json`, started
`2026-08-24T06:56` — the **pre-fix** 101 / 45 / 1 report — and lists **46
differing cases**, while the reverse run from the same sweep (145 / 0 / 2,
started 05:02:01, sitting in the same directory) is ignored. Every one of
those 46 is a phantom: both doors are 0-failed today.

`reverse_baseline/1` ranks candidates by
`{declared full run, cases executed, basename}` and takes the max. The
third element is meant to be "newest", implemented as a string comparison
of the filename — but the suite was renamed from `h2spec` to
`h2spec-reverse` on 2026-08-23, and the legacy reports were deliberately
kept as valid baselines. `conformance_h2spec_2…` and
`conformance_h2spec-reverse_2…` share the prefix `conformance_h2spec`, then
differ on `_` (0x5F) against `-` (0x2D): **the legacy name sorts above
every current-name report, whatever its date.** So as long as one
147-case legacy report exists on disk, it wins, and the forward suite's
per-case `differs-from-reverse` annotations are all measured against
2026-08-24 morning.

`http11probe-forward` gets this right in the same sweep — its baseline is
the reverse run from 17 minutes earlier — because its two suite ids share
no such prefix collision.

**Fixed 2026-08-25.** `baseline_rank/1` ranks on the `YYYYMMDD_HHMMSS`
stamp parsed out of the filename, not on the filename. Legacy-named
reports remain valid baselines — they are just no longer privileged — and
both properties are pinned by tests: a newer current-name report now beats
an older legacy-name one, and a legacy-name report still wins when it
genuinely is the newest.

---

## N11 — `cert_revocation` grades the suite's own certificate — WAIVED {#n11}

**Case:** `serverDefaults/cert_revocation`, `HIGH: Neither CRL nor OCSP URI
provided`, on `testssl-reverse`. **Waived 2026-08-25** (reverse suite only).

testssl is right, and nothing the listener does can change it. The
certificate it grades is the run's own: minted seconds earlier by
`Fixtures.generate_ca_signed_cert/1` from a two-level CA that exists for
the duration of the scan and is deleted with the fixtures. A locally minted
leaf has no `crlDistributionPoints` and no `authorityInfoAccess` because
there is no CRL to publish and no responder to run — providing either would
mean standing up revocation infrastructure for a throwaway CA. The listener
serves whatever certificate the site was given; this one is the suite's.

That makes it a permanent fact of the fixture rather than a decision, which
is bar 1 of the register. It had been left visible on purpose until now, on
the principle that a red line is the cheapest reminder of a behaviour we
might change — but there is no behaviour here to change, and it was the
last permanently-red case on the suite that carried no information.

**Waived on the REVERSE suite only.** `testssl-ingress` scans the
operator's own endpoint certificate, where the same case grades a real
certificate and stays scored. **What would reopen it:** the reverse suite
learning to scan an operator-supplied certificate, at which point the case
measures that certificate and must count again.

---

## F34 — the SHA-1 legacy schemes OTP keeps for TLS 1.2 — FIXED {#f34}

**FIXED 2026-08-27.** Root-caused 2026-08-25 as far as the fixture, then
finished on the wire: the earlier reading — "the fixture's certificate
triggers it" — was the *visibility* condition, not the cause. **Case:**
`fs/FS_TLS12_sig_algs`, `LOW: … RSA+SHA512 RSA+SHA384 RSA+SHA256 RSA+SHA1`,
red on `testssl-reverse`.

**It is a real probe, not a scanner artifact.** testssl's `run_fs()` builds
the list on the wire: it offers every not-yet-selected scheme, reads back
the one the server SELECTED, removes it and loops. So the tool reports our
own choices — which is why it could not be dismissed the way `FS_KEMs`
eventually was ([N10](#n10)).

**What the server actually does.** Relaying a real `--fs` run through a
byte-level sniffer pairs each ClientHello with the ServerKeyExchange it
produced. The last round of the RSA walk offers only what OTP cannot use
(brainpool ECDSA, Ed25519/Ed448, RSA-PSS-PSS) plus `RSA+SHA224`,
`RSA+SHA1`, `RSA+MD5` — and the server signed that one with
**`rsa_pkcs1_sha1`**. Reproduced away from testssl with a hand-built
ClientHello (`Alternera.RawTlsHello` in test/support): offer that same
set → SHA-1 signature; offer a modern set → SHA-512.

**Why**, and why the option looked inert: `ssl_handshake:do_select_hashsign/3`
filters the client's offer against the server's own supported list. That
list is not `:ssl.signature_algs(:default, :"tlsv1.2")` (which has no SHA-1)
— with TLS 1.3 enabled OTP uses `tls_v1:default_signature_algs([TLS_1_3])`,
which is `default_signature_schemes ++ legacy_signature_schemes`, and RFC
8446's legacy schemes are exactly `rsa_pkcs1_sha1` and `ecdsa_sha1`. They
apply to the TLS 1.2 handshake signature as well. Pinning `signature_algs`
to any explicit list drops them, which is why the fix is one option — the
2026-08-24 measurement that said "changed nothing" is superseded.

**The fixture only decided whether the walk got that far.** With the leaf
issued by an EC CA, RFC 5246 §7.4.2's rule (the client's offer must also
cover the served chain) never eliminates an RSA scheme, so testssl's RSA
walk runs to the end. With an RSA CA the walk dies as soon as
`RSA+SHA256` is removed — same server behaviour, one round earlier. So
changing the fixture would have hidden a real answer, which is the branch
this file warned about.

**The fix** (both front doors — `ReverseProxy.Listener.continue_handshake/4`
and `Proxy.SecureIngress`):

  * `signature_algs: TLSConfig.server_signature_algs/0` — OTP's **TLS 1.3**
    default list minus `rsa_pkcs1_sha1` / `ecdsa_sha1`. ⚠️ Re-measured on
    OTP 29: that subtraction removes **nothing** — `:ssl.signature_algs(:default,
    :"tlsv1.3")` already carries neither scheme, they survive only in `:all`.
    It is the PIN that fixes F34, because leaving the option unset is what
    selects the wider `:all` list (`default ++ legacy`, above). The
    subtraction stays as a guard in case OTP moves them back. Do not delete
    the option on the grounds that the subtraction is a no-op. The TLS 1.3 list is
    the right base for both versions: it carries `rsa_pkcs1_sha256/384/512`
    and the ECDSA/EdDSA schemes, and OTP maps them onto TLS 1.2's
    hash/sign pairs. ⚠️ Pinning the TLS **1.2** default list instead is the
    trap that was reverted on 2026-08-24: it has no TLS 1.3 scheme, so every
    ECDSA/Ed25519 certificate then fails over TLS 1.3 with
    `insufficient_security`.
  * `signature_algs_cert: TLSConfig.server_signature_algs_cert/0` — OTP's
    full list, SHA-1 included — **on the secure ingress only**. Without it
    the pin spreads to certificates (RFC 8446: absent
    `signature_algorithms_cert`, `signature_algorithms` covers them too) and
    SHA-1-signed client certificates that authenticated yesterday stop being
    accepted. The ingress is the only door that authenticates client
    certificates, so it is the only one that pays for that.

⚠️ **The two lists are not cleanly separated in OTP, and the first live run
proved it.** With `signature_algs_cert` set to the full list, testssl's walk
still ended in `RSA+SHA224 RSA+SHA1` — OTP picks the handshake signature out
of that list too. Reproduced with the narrowing walk offline:

| listener options | list testssl would report |
|---|---|
| `signature_algs` pinned + cert list `:all` | …`RSA+SHA256 RSA+SHA224 RSA+SHA1` |
| `signature_algs` pinned + cert list `:all` minus SHA-1 | …`RSA+SHA256 RSA+SHA224` |
| `signature_algs` pinned, **no** cert list | …`RSA+SHA256` — clean |

Hence the split: the **reverse listener sets no `signature_algs_cert`** (it
requests no client certificate, so it has nothing to keep permissive, and a
SHA-1-signed SITE certificate is still served either way — measured), while
the **ingress keeps the full list and accepts the residue** (operator
decision 2026-08-27: client-certificate compatibility wins; `testssl-ingress`
is green regardless, its endpoint certificate being EC).

**The residue is gone on OTP 29.1.1 (measured 2026-09-27).** The table above
was measured on an earlier OTP 29 release. After the upgrade the ingress, with the same
options, answers the legacy-only offer with `insufficient_security`: the
handshake signature is chosen from `signature_algs` alone, and
`signature_algs_cert` is left to judge certificates. SHA-1-signed client
certificates still authenticate there. Nothing in OTP's documentation
promises the separation, so `secure_ingress_tls_accept_test.exs` asserts the
refusal and will fail if a later release changes the selection again.

Measured after the pin: a client offering only SHA-1 gets
`insufficient_security`; RSA, ECDSA and Ed25519 certificates still handshake
over TLS 1.3 and TLS 1.2 exactly as before. Tests:
`test/unit/ssl/tls_config_server_signature_algs_test.exs`, plus a
"TLS 1.2 handshake signatures (F34)" block in
`test/integration/reverse_proxy_tls_test.exs` and
`test/integration/secure_ingress_tls_accept_test.exs`.

**What the fix deliberately does NOT cover.** A TLS 1.2 client that omits
`signature_algorithms` **entirely** still gets a SHA-1 signature —
RFC 5246 §7.4.1.4.1 makes `{sha1, rsa}` (or `{sha1, ecdsa}`) the mandated
default there, and OTP applies it below the option layer, so no
`signature_algs` value can reach it. Measured at both doors and for every
certificate type: RSA leaf under an EC CA, under an RSA CA, self-signed,
and an EC leaf (which yields `ecdsa_sha1`). testssl never sends such a
hello, so it does not colour the suite. Refusing those hellos is possible
at the reverse listener, whose paused handshake exposes
`signature_algs: :undefined` in the ClientHello extension map, but not
cheaply at the other doors — left undone rather than done asymmetrically.
For reference, Go refuses them outright (measured against the host's caddy:
`handshake_failure`), and OpenSSL 3.x rejects SHA-1 handshake signatures at
its default security level.

**The MITM leaf is deliberately left lenient** (`Proxy.Connect`): that
certificate is served to whatever application the operator is debugging,
and refusing a client that offers only SHA-1 would break the application
instead of telling the operator anything.

---

## F35 — A PRIORITY error before the first HEADERS hangs the forward door — FIXED {#f35}

**Found 2026-08-29** by the scheduled sweep, as `h2spec-forward`'s only
red: `http2/5.3.1/2`, "Sends PRIORITY frame that depend on itself" —
*expected GOAWAY / RST_STREAM (PROTOCOL_ERROR) / Connection closed, got
Timeout*, with the run's own diff noting the reverse listener passes it.
The previous forward run was 0-failed, so this is a regression, and its
cause is one commit old.

`56fc1d3d` correctly downgraded a self-dependent PRIORITY from
`{:error, :protocol_error}` — which tore down the whole connection,
unacceptable for the shared upstream holder — to the per-stream
`{:priority_error, sid, :self_dependency}`. `H2HolderCodec` handles that
signal properly, **including escalating back to a connection error when the
stream is idle**, because §6.4 forbids RST_STREAM on an idle stream. That
is why the reverse door, which dispatches straight into the codec, still
passes.

The forward door reaches the codec only through the pre-HEADERS peek loop,
and the peek had no clause for the new frame shape: it fell through
`answer_frame/4`'s catch-all, `find_authority/2` reported `:not_found`, and
the loop went back to `do_recv` waiting for a HEADERS that h2spec was never
going to send — because h2spec was waiting for our GOAWAY. Both sides wait;
h2spec times out at 3s. **The same F15 lesson as the idle-stream rules, one
frame shape later:** the frames that trigger these cases are never followed
by a HEADERS, so a frame the peek merely ignores is a frame nothing ever
answers.

The neighbours confirm the shape. `5.3.1/1` (self-dependency in a HEADERS
priority field) passes — that same commit gave it an explicit peek clause.
`6.3/1` and `6.3/2` (bad-length PRIORITY) pass because h2spec opens a stream
with HEADERS first, so the peek is already done. The hole is reachable only
when a PRIORITY error frame is the first thing on the connection.

**Fixed 2026-08-29.** `answer_frame/4` halts on `{:priority_error, _, reason}`
while no HEADERS has been seen, with the codec's own codes —
PROTOCOL_ERROR for `:self_dependency`, FRAME_SIZE_ERROR for `:frame_size`.
The `:frame_size` half was a latent twin h2spec does not reach; it is fixed
and tested at the same time. A well-formed PRIORITY is still passed through
untouched (§5.3.2 deprecates the signal, and refusing one would break every
client that still sends one ahead of its first request).

---

## F36 — Our own dead backend is reported as 51 garden findings — FIXED {#f36}

**Found 2026-08-29,** same sweep. `http-garden-reverse` recorded **0 / 53
passed, 51 failed (+51 new)** — and every one of the 51 is `[poisoned]`,
the driver having logged `CANARY FAILED: alternera` from case 1
onward. Our canary never round-tripped once in seven minutes: we had no
working backend for the whole run.

The answers underneath were **correct**. `trophy/01-cl-0x10` has us
refusing with a 400 and haproxy, nginx and pound all refusing too — a pass.
The malformed cases never needed a backend at all, because
`ReverseProxy.Ingress` refuses them before dispatch; only the canary
exercises the full path, so the run looked plausible while measuring
nothing.

This is [F29](#f29) from the other side. That gate invalidates a run when a
**reference's** canary fails on every case, and its moduledoc explicitly
declined to check ours, on the reasoning that a payload poisoning us is the
`fail [poisoned]` verdict — a result. True for one case; false for all of
them, where it is not a statement about any payload but the same "fixture
was never up" failure, and worse than the reference version because every
case is then attributed to us as a regression.

**Fixed 2026-08-29.** `validity_problems/2` applies the identical rule to
`us` as to the references, subject to the same `@min_canary_sample` floor,
so this run is reported as an error telling the operator to re-run rather
than diffed into 51 phantom findings.

**Root cause, found the same day by the gate's own second red.** The rerun
failed identically, and the driver's quirk-probe output named it: the echo
reported that we "left some extra data on the end of the request stream",
and the data was `\x00\x00\x06\x04…` — an HTTP/2 SETTINGS frame followed
by an HPACK HEADERS block. We were speaking **h2c prior-knowledge at an
HTTP/1.1-only echo**.

Not a proxy defect: the shared tenant carried
`outbound_protocol_preference: :http2`, whose resource default is
`:http1`. That is condition 2 of the H1→H2 bridge auto-engage in
`H1PoolForwarder`, so every well-formed request through the reverse door
bridged to h2c and died at an origin with no ALPN to fall back from —
while the malformed cases still got their `400` from `ReverseProxy.Ingress`
BEFORE dispatch, which is exactly why the run looked plausible. The H1→H2
bridge system tests set that flag, and the scheduled system run killed by a
server restart at 12:25 never restored it; the first poisoned garden run
was at 13:04.

The suite's existing guard could not have caught it. `with_protocols/5`
only ever WIDENS a protocol list, so its `[:http1]` argument is a no-op on
a tenant that already allows http1 — and the preference is not a list at
all. `Fixtures.steer_warnings/1` now warns when the tenant's outbound
preference is an H2 variant or the allowed list has no H1 variant.
`http-garden-reverse` returned to **51 / 0 / 2** with the preference reset
to `:http1`.

As a related guard, `Fixtures.warn_interfering_state/2` now warns before
every garden run — both doors, where only the forward one warned before —
about enabled pipelines (routing rules when this was written) **and** enabled mocks/spies, either of which
silently changes what the suite measures. `:probe` tests are deliberately
excluded and `Fixtures.interfering_tests/1` pins that: `TestMatcher` rejects
probes before matching, so a leftover probe cannot intercept anything —
though one with empty conditions reads exactly like a catch-all mock, and
the triage of this very run lost time to that misreading.

---

## F37 — An HTTP/2 message that contradicts its `content-length` is forwarded — FIXED {#f37}

**Found 2026-09-29** by reading the code while tracing how truncated bodies
are recorded, not by a suite: every suite here drives the request
direction, so none can see it. RFC 9113 §8.1.1 makes a message malformed
when its `content-length` does not equal the sum of its `DATA` payloads,
and an intermediary "MUST NOT forward a malformed request or response" but
must treat it as a stream error of type `PROTOCOL_ERROR`.

On the HTTP/2 to HTTP/2 path, `H2HolderCodec.handle_response_data/4`
forwarded each `DATA` frame and released the stream on `END_STREAM`
without counting, and `H2ConnectionHolder` never reads the header. An
upstream that sent fewer or more bytes than it declared was relayed as is,
and its row recorded a completed exchange. Unlike HTTP/1.1 this cannot
desynchronise the connection, since every stream is framed by its own
`END_STREAM`; the harm is forwarding what the RFC forbids forwarding, and
recording a broken response as whole.

The HTTP/1.1 to HTTP/2 bridge did count, in `H1ToH2Translator`
(`verify_response_content_length/1` at the end, a running bound per
`DATA` frame), and closed the client connection. But the terms it
produced — `{:response_content_length_mismatch, _, _}` and
`{:protocol_violation, _}` for an overflow, `DATA` before `HEADERS`,
`DATA` on a bodyless response and a 1xx with `END_STREAM` — had no
`Termination.classify/1` clause, so every one of those rows read
`proxy_error / unclassified`.

**Fixed 2026-09-29.** The codec counts an upstream stream's `DATA` against
the length its final head declares (the answer to `HEAD`, a `204` and a
`304` are not counted: they may declare a length they do not carry). The
frame that breaks the count is withheld — bytes past the length, or an
`END_STREAM` short of it on `DATA`, the head or the trailers — the client
stream is reset with `PROTOCOL_ERROR`, an upstream stream still sending is
reset too, and the row records `upstream_aborted / upstream_protocol_error`.
The bridge's terms now classify to the same pair. Regression tests:
`test/alternera/proxy/streaming/h2_holder_codec_content_length_test.exs`
and the two content-length cases in
`test/alternera/proxy/streaming/bridge/h1_to_h2_bridge_termination_test.exs`.

**The request direction had the same hole.** Only `H2ToH1Translator`
counted requests, so an HTTP/2 request bridged to HTTP/1.1 was refused
(F16's `{:content_length_overflow, …}`) while the same request sent to an
HTTP/2 upstream was forwarded. The h2spec `8.1.2.6` cases did not show it:
in the run F16 measured, those requests went through `H2ToH1Translator`
(its log names it), so they were counted.

**Fixed 2026-09-29.** The codec now counts a client's request `DATA`
against its `content-length` on every stream it keeps and does not bridge
(forwarded to a holder, held for body inspection, answered by a mock),
before the frame goes on. The frame that breaks the count is withheld,
the client stream is reset with `PROTOCOL_ERROR`, the upstream half is
cancelled, and the row records `proxy_refused / request_framing` in the
`request_body` phase — the classification the bridge's terms already had.
A head that ends the stream while declaring a body is refused before
dispatch, like the other head-time refusals, without a row. Covered in the
same test file.

---

## F38 — An HTTP/1.0 client is sent a chunked response — FIXED {#f38}

**Found 2026-10-12** by the spec 047 system test
`system_test/pipeline_body_streaming_test.exs` ("B-26", pinned there as
divergence D-11), not by a conformance suite: the probes send their
HTTP/1.0 cases to an origin that answers with a length, and the garden
compares requests only. RFC 9112 §6.1: "A server MUST NOT send a response
containing Transfer-Encoding unless the corresponding request indicates
HTTP/1.1 (or later minor revisions)", and §7.1: a recipient of chunked
must be able to parse it, which an HTTP/1.0 client is not required to.

At the forward door, `GET http://localhost:PORT/gen/300/1/binary
HTTP/1.0` to an upstream answering `Transfer-Encoding: chunked` came back
as `HTTP/1.1 200 OK` with `transfer-encoding: chunked` and
`12C\r\n…\r\n0\r\n\r\n` in the body: the H1 codec relays the response
head as the upstream wrote it (`do_recv_phase_streaming/7`) and the body
raw. An HTTP/1.0 client reads the chunk-size lines as content. The same
held for every head the codec writes itself without a length:

* a response pipeline whose body went over the hold
  (`body_inspect_max_bytes`, bypassed) — `stream_response/6` already held
  for an HTTP/1.0 client, but the overflow leg re-framed what it passed
  through as chunked (`spy_overflow_leg/6`);
* a held body sent on as it was (`buffered_payload/4`, `{:as_is, _}`),
  which was chunked although its length was in hand;
* a mock or pipeline answer over the inline threshold
  (`mock_sent_headers/3`);
* the H1→H2 bridge, which frames an HTTP/2 response without
  `content-length` as chunked (`emit_response_head_immediately/4`, and its
  spy/hold overflow and as-forwarded legs).

The reverse door runs the same codec, so it had the same defect. The
H2→H1 bridge does not: its client speaks HTTP/2.

**Fixed 2026-10-12.** One rule on every path: an HTTP/1.0 client never
gets `Transfer-Encoding`. A body whose length the head can carry goes with
`Content-Length` — a held body as it was, a mock or an answer of any size.
A body whose length is not known when the head goes out is
close-delimited (§6.3 rule 8): no framing header, `Connection: close`,
the bytes written decoded, and the connection closed after the last one,
even when the client asked for `keep-alive`. A relayed chunked head loses
`Transfer-Encoding`, `Content-Length`, `Connection` and `Keep-Alive`
(`H1PoolForwarder.dechunk_for_http10/5`) and the body is decoded by the
connection's own `H1ChunkedDecoder` (`recv_body_to/4` with
`unwrap_chunked: true`); a bodyless answer (`HEAD`, 204, 304) loses only
the `Transfer-Encoding` line. Trailers are dropped from the wire, which
§7.1.2 permits, and kept in the recording. The bridge gets a
`:close` response framing that does the same. The recording names the
`Connection` and framing that were sent.

Regression tests: the "HTTP/1.0 client, chunked upstream (F38)" cases in
`test/alternera/proxy/streaming/h1_pool_forwarder_test.exs`, and
"an HTTP/1.0 client over the hold gets it untouched, close-delimited" in
`test/alternera/proxy/streaming/h1_response_body_transform_test.exs`.
The B-26 system test asserts the over-the-hold case end to end.

---

## Head rules added by the 2026-12 security review

Not suite findings: these came from a review of the HTTP/1.1 request path,
and are recorded here because they change what the shared head grammar
refuses at both doors (400 and close, in
`H1PoolForwarder.validate_request_head_framing/3` and
`validate_request_line_syntax/3`). None was run against the suites when it
landed; each is a refusal of a head two hops read differently, which the
normative suites score as a pass, so a red after them is new.

* **HTTP/1.0 with `Transfer-Encoding`** (RFC 9112 §6.1: faulty framing).
  The request line goes upstream as the client wrote it, so the chunks were
  relayed on an HTTP/1.0 request an upstream may read as bodiless. The
  response direction is [F38](#f38).
* **A port that is not a port**, in `Host` or an absolute-form target:
  digits alone, 1 to 65535, or empty (`H1Grammar.valid_authority_port?/1`).
  `Integer.parse/1` read `a:80abc` as port 80 and the text was forwarded.
  A `Host` byte outside US-ASCII is refused with the other forbidden bytes.
* **More than one `Upgrade` line.** The WebSocket handoff read one and sent
  them all, offering `h2c` beside the handshake. A protocol list in one
  line is still accepted.
* **A `CONNECT` the forwarder reads** (a later request of a forward
  connection, or one inside an intercepted tunnel) is answered 405, as on
  the reverse door: [N4](#n4) is about the `CONNECT` that opens a
  connection, which `Proxy.Connect` serves.
* **A path an upstream may read as another path** (security finding F9),
  at the **reverse door only**: the target is first normalised
  (`H1Grammar.normalize_target/1` decodes a percent-encoded unreserved
  character, so `/%7Euser` is matched and forwarded as `/~user`), then
  refused with 400 when it still holds a `#`, a dot segment (`.` or `..`,
  also spelled `%2E`, before `;parameters`, or between encoded slashes,
  `/x%2F..%2Fadmin`), a backslash, `%5C` or `%00`
  (`H1Grammar.ambiguous_path?/1`). The ingress, the forwarder (for the
  later requests of a connection) and the HTTP/2 holder's arrival run it,
  and HTTP/2 answers 400 as HTTP/1.1 does. Pipelines match the path as
  written and most upstreams resolve it, so `/x/../admin` stepped around a
  pipeline guarding `/admin`. The forward door keeps its rule ("refuse
  what we cannot faithfully represent") and forwards such a path as
  written; a path a pipeline writes is not judged on either protocol.
  Unlike the rules above, this one refuses heads that are well formed:
  rerun `http-garden-reverse` and `http11probe-reverse`, whose fragment
  case (`/path#frag`) it now answers 400.

## Still open from the other suites

Not from the garden, not triaged here, listed so this file is the one place
to start. Details in [CONFORMANCE_TESTING.md](CONFORMANCE_TESTING.md).

* The **45 red h2spec cases were triaged** as [F16](#f16)–[F23](#f23) and
  [N5](#n5) (8 + 1 + 5 + 4 + 3 + 9 + 14 + 1 = 45); the HPAX Huffman crash
  that used to head this list is [F18](#f18). The forward door reproduces
  every one of them plus the four that remain of [F15](#f15) (it was nine;
  `4d0d550f` closed the five SETTINGS ones). What the earlier note
  called "17 §8.1.x hangs" turned out to be eight wrong error codes
  ([F16](#f16)) and nine validation gaps ([F22](#f22)) — the codec answers
  the first group in under a millisecond. **All of them are now fixed**
  (`35a79d51` closed F15 and F19–F23): `h2spec-reverse` is **145 / 0 / 2**
  and `h2spec-forward` **144 / 0 / 3**, reproduced unattended by the
  [2026-08-25 sweep](#sweep-2026-08-25). The only cases either door does
  not pass are waived — [N5](#n5), [N7](#n7), and h2spec's own
  `http2/6.9.2/2` skip.
* **One testssl decision, not a defect:** the endpoint certificate was minted
  for 3650 days (default now 365). The reverse listener advertising `RSA+SHA1`
  among its TLS 1.2 signature algorithms was a real defect after all — [F34](#f34),
  **fixed 2026-08-27** by pinning `signature_algs` at both front doors
  (`TlsConfig.server_signature_algs/0`). A third
  testssl red appeared on 2026-08-24 and is the **scanner's**: the ingress
  `cert_chain_of_trust` fails because testssl's bundled OpenSSL 1.0.2
  refuses the `CA:FALSE` endpoint leaf as a trust anchor — waived,
  [N8](#n8). The 3650-day endpoint certificate default became 365 days the
  same day (persisted certificates keep theirs until rotated). The two `[fixture]` reds on the reverse suite (`HSTS`,
  `BREACH`) were closed the same day by fixing the fixture upstream.
* **One Autobahn red** (`6.1.2`) attributed to the fixture, not the proxy —
  **waived 2026-08-24** ([N9](#n9)); `autobahn-server` now reads 516 / 0 / 1.
* **A rare flake in the unit suite, harness-side, not a proxy defect.**
  `h1_pool_forwarder_test.exs` "a legal coding list ending in chunked is
  still forwarded (F2 guard rail)" fails roughly once in 30–100 runs with
  `** (MatchError) ... {:error, :closed}` at `serve_one/3`. The fake upstream
  is `spawn_link`ed and asserts `:ok = :gen_tcp.send(sock, response_bytes)`;
  the test sends `Connection: close`, so when the forwarder closes first the
  send returns `{:error, :closed}`, the MatchError propagates through the
  link and kills the test. Measured 0/30 both with and without the
  2026-08-24 chunk changes after an initial 1/12 — it predates them.
  The fix is in the harness (tolerate `{:error, :closed}` in `serve_one/3`),
  not in the forwarder.

## What the garden has not looked at yet

So the absence of findings below is not evidence of their absence:

* **The forward proxy's TLS leg and CONNECT-MITM inner requests.**
  `http-garden-forward` measures the plain forward port only; the secure
  ingress reaches the same forwarder but the identity there is a
  certificate, not an IP, so the relay would have to carry TLS
  ([HTTP_GARDEN_FORWARD_PLAN.md](design/HTTP_GARDEN_FORWARD_PLAN.md) §11).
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
  status line or an impossible `Content-Length` is measured by no suite.
  The proxy's own tests cover the response head
  (`h1_connection_test.exs`, `websocket_upgrade_test.exs`).
