# Plan — the `h2spec-forward` conformance suite

> **Status of this document:** a dated decision record (2026-08-23). The
> operator documentation for the suite is
> [CONFORMANCE_TESTING.md](../CONFORMANCE_TESTING.md); code and tests cite
> this file by section number for the reasoning behind specific choices.

Date: 2026-08-23. Supersedes the planning brief (since deleted), whose
spike this document records in §2.

**Status: built and baselined 2026-08-23.** The spike found a defect that
blocked the suite outright (§3), fixed the same day; the suite exists,
runs from `./conformance/run_conformance.sh h2spec-forward`, and its first
baseline is **147: 92 / 54 / 1**. §12 records where this plan was wrong.

The model was the http11probe plan (since folded into
[CONFORMANCE_TESTING.md](../CONFORMANCE_TESTING.md)): §0 is the
decision table, §12 is reserved for where the build proves it wrong.

## 0. Decisions in one screen

| # | Question | Decision |
|---|---|---|
| 1 | h2c or TLS | **h2c prior knowledge on the plain proxy port**, h2spec without `-t`. Measured (§2.2): the port detects the preface and returns server SETTINGS from an IP-authed source; no TLS fixture, no certificate, and it is what the garden and probe forward suites measure. The h2c-in-TLS leg and the CONNECT-MITM inner-H2 path share the same entry (`Http2Handler.attempt_streaming_forward/4`), so whatever this suite finds applies to all three — they are not separate targets, they are the same code behind different transports. |
| 2 | **Blocker** | **The forward door never ACKs the client's SETTINGS before the first HEADERS** (new finding **F13**, §3). h2spec's handshake waits for that ACK before sending anything — 43 of 44 `generic` cases time out, the origin sees zero requests. Not an h2spec quirk: RFC 9113 §6.5.3 says the ACK MUST be emitted immediately. **Fix first, then measure.** The tactical fix (§3.2-A) is ~30 lines; the structural one (§3.2-B) is sized by the measured baseline, not guessed now. |
| 3 | `:authority` | h2spec sends **no `Host`**, so the forward door routes on `:authority` (`forward_proxy_host_override/3` only overrides when a usable `Host` is present — verified). `:authority` = the name h2spec dialled, so **split-horizon naming, reused unchanged**: the probe's `http11probe` name, `/etc/hosts` → `127.0.0.5`, already on this machine's SSRF allowlist. Port `18081` ≠ `8888` keeps it clear of the port-only self-loop check (`authority_points_to_self?/1`). No new host prerequisites. §4 |
| 4 | Origin | **`ProbeUpstream` on `127.0.0.5:<port>`** — it takes `ip:`, `OkUpstream` is pinned to `127.0.0.1`. Both answer `200 "OK"` to `GET /`, so the flow-control cases that need one body byte behave the same at both doors. The bridge is **held constant, not measured**: the reverse suite also uses an H1 origin, so both baselines exercise H2 ingress + the H2→H1 bridge and the diff isolates the door. An H2 origin as control is a later experiment, not part of this suite. §5 |
| 5 | Tenant gate | `Fixtures.with_protocols(api, log, [:h2c], [:http1], …)`. The System Test tenant already allows `h2c` inbound (verified 2026-08-23), so the lever is a no-op here and load-bearing elsewhere. A gate refusal is `SETTINGS + GOAWAY(HTTP_1_1_REQUIRED)` on every case — the preflight (§8) must tell that apart from a finding. |
| 6 | Runner shape | **`listener: :reverse \| :forward` on `H2specRunner`**, the probe/garden precedent; one suite file per listener; `H2spec` sections/timeouts unchanged. The forward branch adds: gateway resolution from inside a container, relay + origin lifecycle (copied from `Http11ProbeRunner`, not shared — the two runners' fixture stacks differ enough that a helper would be a third thing to read), and `--add-host <name>:<gateway>`. §6 |
| 7 | Reporting | `H2specJunit` stays a parser. A new **`H2specReport.annotate_with_reverse/3`** beside it, the probe's shape: a case differs when its **status** differs. Nothing richer — h2spec's per-case `detail` ("expected GOAWAY … got Timeout") is already the best attribution available and is carried verbatim, and there is no origin stamp to derive `answered_by` from in H2 (the JUnit never sees the body). §7 |
| 8 | Validity gates | Three, all new to this runner: **(a)** a preflight `GET /` over h2c through the chain before the run, classified as gate-refusal / unauthenticated / unreachable / ours; **(b)** the origin must survive the run (probe precedent); **(c)** a uniform-timeout refusal: if more than 80 % of executed cases are `Timeout`, refuse the report — that is what F13 looks like, and what a relay dying mid-run looks like. h2spec's all-or-nothing JUnit already covers the abort case. §8 |
| 9 | Expected failing set | **Reverse 45 + a peek-stage block of 20–35**, predicted, §9. The 45 are codec and should reproduce exactly. The block is new: every case whose trigger frame precedes the first HEADERS meets the peek loop, not the codec, and the peek loop answers only PING — it times out on the rest, or refuses with `HTTP_1_1_REQUIRED` where the case expects `PROTOCOL_ERROR`/`FRAME_SIZE_ERROR`. **That block is the suite's reason to exist**, and the first measurement sizes §3.2-B. |
| 10 | Prerequisites | Forward: docker (`summerwind/h2spec` is pulled; amd64 under emulation on this Mac, works), `127.0.0.5 http11probe` in `/etc/hosts`, the name on the SSRF allowlist, aliases `127.0.0.3`/`127.0.0.5` — **all already true here**. `run_conformance.sh` gets the same `REQUIRE_HOSTS`/`REQUIRE_ADDRS` block as `http11probe-forward`. |

## 1. What the suite measures

The same 147 assertions as `h2spec-reverse` (RFC 7540 §§3–8, HPACK, generic
exchanges), through the forward proxy port's h2c prior-knowledge path.
The reverse suite measures `ReverseProxy.Ingress` → `H2HolderCodec`; this
one measures `HttpProxyServer.handle_http2_connection/4` →
`Http2Handler.attempt_streaming_forward/4` (the peek loop) →
`H2HolderCodec`. The diff between the two is therefore **the peek loop**
— a stage the reverse door does not have — plus any forward-only routing
(`:authority` dial, host override, self-loop guard).

The tooling research (since deleted) inferred that the 45
reverse reds "apply to the forward door too, because the same codec
serves forward H2". The spike shows the inference is incomplete in the
other direction: the forward door has reds the reverse door cannot have.

## 2. The spike, as run (2026-08-23)

Script: `scripts/h2spec_forward_spike.exs` — `ProbeUpstream` on
`127.0.0.5:18081`, `LoopbackRelay` `127.0.0.1:18081 → 127.0.0.1:8888`
from `127.0.0.3`, then
`docker run --add-host http11probe:192.168.65.254 summerwind/h2spec -h http11probe -p 18081 --strict -o 3 generic`.

### 2.1 Run 1 — uniform `EOF`, 0.08 s

Every case `Error: EOF` instantly. Not a verdict: the proxy's log shows
it **restarting at 13:28:59**, mid-spike. Recorded because it is the
cheapest way to get a uniformly wrong run and the validity gate in §8(c)
must catch it (it will read as "connection refused" in the preflight).

### 2.2 Run 2 — 1 / 44, every other case `Timeout`, origin answered 0

```
  1. Starting HTTP/2
      ✔ 1: Sends a client connection preface
  2. Streams and Multiplexing
    × 1: Sends a PRIORITY frame on idle stream          Error: Timeout
    …
  4. HTTP Message Exchanges
    × 1: Sends a GET request                            Error: Timeout
```

Proxy log, once per case: `[Http2Handler] refusing H2 connection:
{:recv_for_headers, :closed}` — the peek loop waited for HEADERS until
h2spec gave up and closed.

What this run proved, independent of the blocker:

* the relay's `127.0.0.3` source **is** IP-authed on the forward port
  (no close-with-zero-bytes, no 407-equivalent);
* the preface is detected and the tenant gate passes (no
  `GOAWAY(0xb)`);
* `http11probe:18081` is a usable `:authority` — the peek never got far
  enough to dial, but the routing code (§0 #3) was read, not guessed.

### 2.3 The diagnosis, without h2spec

Raw socket from `127.0.0.3`: preface + empty SETTINGS, then listen 2 s:

```
frames {type, flags, stream, len}: [{4, 0, 0, 12}, {8, 0, 0, 4}]
recv ended with :timeout
```

Server SETTINGS and a WINDOW_UPDATE, then silence. **No SETTINGS ACK.**
h2spec's `handshakeAsClient` (spec/connection.go, verified from source)
loops `for !(local && remote)` where `local` is set only by an ACK — it
never sends HEADERS. The proxy ACKs the client's SETTINGS only once
`H2HolderCodec` replays `prefix_bytes` after the first HEADERS
(`handle_inbound_frame({:settings, false, _})` at
h2_holder_codec.ex:2442). Deadlock by construction.

The peek loop (`do_read_until_first_headers/6`, http2_handler.ex:704)
already answers PINGs inline for exactly this reason — "a client that
pings without immediately opening a stream would otherwise block" — and
the SETTINGS ACK is the same bug one frame type over.

## 3. F13 — no SETTINGS ACK before the first HEADERS

### 3.1 The finding

Every forward-door H2 entry point — plain h2c
(http_proxy_server.ex:1281), h2c inside the TLS leg (:917), and the
CONNECT-MITM inner H2 (connect.ex:1549) — goes through
`attempt_streaming_forward/4`, which sends the server preface and then
**reads until the first HEADERS before handing the connection to the
codec**. Until then it is a second, minimal H2 endpoint that implements
PING-ACK and nothing else. RFC 9113 §6.5.3: after applying a SETTINGS
frame "the recipient MUST immediately emit a SETTINGS frame with the
ACK flag set". We emit it only after the first request.

Who it bites: any client that completes the handshake before opening a
stream. curl, browsers, Mint, Go's client and the relay load tests all
send HEADERS without waiting, which is why this went unnoticed through
030's h2c work. Strict clients (h2spec, nghttp2-based tooling with
`--wait-for-settings`-style handshakes) hang until their own timeout.

Severity **Medium**: no desync, no crash, one connection; but it is a
MUST on every H2 entry point of the product's main port, and it hides
the whole peek-stage block of §9 behind a timeout.

### 3.2 Fix options

**A — tactical (recommended first, ~30 lines + tests).** In
`do_read_until_first_headers/6`, ACK every non-ACK SETTINGS frame inline
next to `ack_pings_inline/3`, count them, and pass the count to the codec
as `prefix_settings_acked: n` so that `handle_inbound_frame({:settings,
false, _})` still *applies* the first `n` replayed SETTINGS (flow window,
HPACK table — the replay order is preserved, so 6.5.3/1's "last value
wins" holds) but does not ACK them twice. Mirrors `initial_settings_sent`.
Tests: a unit test on the peek (preface + SETTINGS → ACK within the peek,
before any HEADERS) and one on the codec (`prefix_settings_acked: 1`
with a replayed SETTINGS → no second ACK).

Why not strip the ACKed SETTINGS from `prefix_bytes`: the prefix is the
verbatim record the codec replays; editing it is the kind of change that
breaks the next reader's assumption.

**B — structural (sized by the measured baseline).** The peek exists
because `H2HolderCodec` is 1:1 with an upstream authority and needs it
before it starts. A codec that starts at byte 0 and resolves its upstream
at the first HEADERS (a "deferred upstream" state, with
`dispatch_peeked_headers/12`'s three routing branches moved inside)
deletes the second endpoint entirely — every pre-HEADERS frame then gets
the codec's real handling and error codes. That is a day's work in the
codec's state machine and should be decided against the measured
peek-stage block (§9), not against this prediction. If the block is small
and all timeouts, A plus a couple of inline answers is enough; if it is
the predicted 20–35 with wrong error codes, B is the fix.

### 3.3 What A does NOT fix, by design

Frame-level errors before the first HEADERS (`{:frame_parse, _}`,
`{:hpack_decode, _}`) still exit the peek via `refuse_connection/3`,
which answers `SETTINGS + GOAWAY(HTTP_1_1_REQUIRED 0xD)` whatever the
cause. h2spec checks the error code, so cases expecting
`PROTOCOL_ERROR`/`FRAME_SIZE_ERROR`/`COMPRESSION_ERROR` stay red. That is
correct for the first baseline: the suite should *see* the peek stage,
not have it papered over case by case.

## 4. Topology

Identical to `http11probe-forward` (see `Http11ProbeRunner`'s moduledoc
for the full argument; none of it changes for H2):

```
h2spec (container) ─► http11probe:18081 ─(--add-host http11probe:<gateway>)─► host:18081  LoopbackRelay
                                                                                └─► 127.0.0.1:8888 from 127.0.0.3
proxy: :authority http11probe:18081 ─► /etc/hosts 127.0.0.5 ──────────────────► 127.0.0.5:18081  ProbeUpstream
```

* **Name**: `http11probe`, reused. The name is the tool's on the probe
  side but it is only a split-horizon label here, and a second name would
  need a second `/etc/hosts` line, a second allowlist entry and a proxy
  restart for zero measurement value. `H2SPEC_TARGET_NAME` overrides, as
  the probe's does.
* **Port**: `18081`, one above the probe's `18080`, so the two suites can
  run back to back without waiting for each other's `TIME_WAIT`.
  `H2SPEC_PORT` overrides; it must be free on both `127.0.0.1` (relay)
  and `127.0.0.5` (origin), and must not be `8888`.
* **Gateway**: resolved from inside a container (`getent hosts
  host.docker.internal` in the h2spec image — it is alpine-based and has
  getent; verify in step 3), because `host-gateway` is IPv6 on Docker
  Desktop 29.6. On Linux the relay binds the gateway, not `0.0.0.0`.
* **Native h2spec** (`brew install h2spec`, or the runner bundle): no
  container, so no gateway; the relay binds loopback and `-h` still has to
  be the split-horizon name — it resolves to `127.0.0.5` on the host, so
  the native runner must connect to the *relay* by address while h2spec
  sets `:authority` from `-h`. h2spec has no separate "connect address"
  flag, so **the native runner cannot be used for the forward suite as-is**;
  step 3 confirms and the runner refuses `{:binary, _}` for `:forward`
  with a message saying so. (The reverse suite keeps both runners.)

## 5. Origin

`Conformance.ProbeUpstream` on `127.0.0.5:<port>`: takes `ip:`, never
refuses, answers `GET /` with `200 "OK"` like `OkUpstream`, `HEAD` with no
body, `POST` by echoing the body. The four `generic/4` exchanges are the
only cases that reach it; everything else is decided by the proxy.

One thing to verify in step 4: `generic/4/4` (POST with trailers) crosses
the H2→H1 bridge as chunked-with-trailers, and `ProbeUpstream` was written
for the probe's corpus, not for trailers. If it answers anything but 200,
that is the fixture, and the case gets the probe-style `[origin]`
attribution rather than a red.

`OkUpstream` is not extended with an `ip:` option: two origins with
overlapping jobs is already one too many, and the probe origin's
"never refuse" contract is the one a conformance fixture should have.

## 6. Runner

`H2specRunner` gains `listener: :reverse | :forward` (default `:reverse`,
so the existing suite file and tests are untouched). The forward branch:

1. `resolve_runner/1` as today, but `:forward` + `{:binary, _}` →
   `{:error, "native h2spec cannot target the forward door — see §4"}`.
2. `resolve_gateway/1`, `relay_bind/2`, `with_origin/5`, `with_relay/4`
   — copied from `Http11ProbeRunner` with the probe's env names swapped
   for `H2SPEC_*`. Deliberately copied (§0 #6).
3. Fixtures: `Fixtures.with_protocols(api, log, [:h2c], [:http1], …)`
   wraps origin → relay → preflight → h2spec. No site, no certificate, no
   reverse-proxy flag.
4. `h2spec_args/3`: `-h <name> -p <port> --strict -o <s> -j <junit>`;
   **no `-tk`**. The docker invocation adds
   `--add-host <name>:<gateway>`.
5. `target` in the report:
   `%{"host" => name, "port" => port, "via" => "relay from 127.0.0.3", "protocol" => "h2c"}`.
6. Suite file `conformance/suites/h2spec-forward.exs`, registry entry
   `h2spec-forward` (`target: "forward proxy port (h2c)"`, `requires:
   [:docker]`), `run_conformance.sh` case with the probe's
   `REQUIRE_HOSTS`/`REQUIRE_ADDRS`.

Environment, forward only:

```
PROXY_HOST / PROXY_PORT     the forward proxy (default 127.0.0.1:8888)
H2SPEC_PORT                 relay AND origin port (default 18081)
H2SPEC_TARGET_NAME          split-horizon name (default http11probe)
H2SPEC_RELAY_BIND           relay listen address (loopback, or the bridge gateway on Linux)
H2SPEC_SOURCE_IP            relay source (default 127.0.0.3)
H2SPEC_ORIGIN_IP            origin bind (default 127.0.0.5)
```

## 7. Report

Same schema as `h2spec-reverse`, plus what the probe's forward report carries:

* `observations.reverse_baseline` — `{path, compared, differing}` from
  `H2specReport.annotate_with_reverse/3`, new module beside
  `H2specJunit` (the JUnit module stays a parser). The baseline lookup is
  the probe's `reverse_baseline/1` rule: newest *completed full* `h2spec-reverse`
  report under `reports_dir`, else newest completed subset. Each differing
  case gets `[differs-from-reverse]` in `detail` **prepended**, keeping
  h2spec's own "expected … got …" text — that text is the attribution.
* "Differs" = status differs. `detail` is deliberately not compared: the
  same red with "got Timeout" at both doors is the same red, and the
  per-case timeout makes durations noise.

## 8. Run validity — three gates

h2spec's JUnit is all-or-nothing, so the abort case is already an
`error`. The forward door adds three ways a run is uniformly wrong while
h2spec happily writes 147 verdicts:

| gate | what it catches | mechanism |
|---|---|---|
| **(a) preflight** | tenant gate (`GOAWAY 0xb`), unauthenticated source (close with zero bytes), proxy down (`econnrefused` — §2.1), F13 itself (timeout) | before h2spec: one raw h2c exchange through the relay from the runner BEAM — preface + SETTINGS, expect a SETTINGS ACK within 2 s, then `GET /` with `:authority <name>:<port>`, expect `:status 200` and the origin's request count to go 0→1. Each failure shape gets its own hint, probe-style (`classify_preflight/3`). The handshake half of this is the §2.3 probe, kept as the test. |
| **(b) origin survived** | an origin that died mid-run turns the rest into proxy-produced errors | `ProbeUpstream.alive?/1` after the run — probe precedent, verbatim |
| **(c) uniform timeout** | relay or proxy dying *during* the run (every later case `Timeout`), or the F13 shape regressing | refuse the report when > 80 % of executed cases are `Timeout`; skipped for selections under 20 cases. The reverse baseline has 22 timeouts in 147 (15 %); the F13 run had 43 in 44 (98 %). |

The preflight also replaces the reverse runner's `check_listener/1` for
the forward case, since "port open" proves nothing about a relay chain.

## 9. Expected failing set — predicted before the first run

**Reverse 45, expected to reproduce exactly.** They are all inside the
codec (22 timeouts in §5.1/§8.1.2.x, 16 "got DATA" where a refusal was
due, 6 flow-control "got HEADERS", 1 RST_STREAM) and nothing in the
forward path changes the codec. Any of these flipping green on the
forward door is a fixture error, not progress.

**Forward-only block, predicted 20–35 cases.** h2spec's connection-level
cases send their trigger frame right after the handshake, **before any
HEADERS**. On the forward door that frame reaches the peek loop, whose
router (`H2FrameRouter`) either rejects it — then `refuse_connection/3`
answers `GOAWAY(HTTP_1_1_REQUIRED)`, the wrong code for every case that
names one — or passes it through as a frame the peek ignores, so the case
times out. Candidates, by section, with the reverse status in brackets:

| section | cases | reverse | forward prediction |
|---|---|---|---|
| 3.5 | invalid preface | pass | pass — refused before the peek |
| 4.1 | unknown type / flag / reserved bit, then PING | pass ×3 | **pass** — router tolerates, peek ACKs the PING |
| 4.2/2–3, 4.3/1 | oversized frame, invalid header block | pass | **red** — router/HPACK error → `0xD` instead of `FRAME_SIZE_ERROR`/`COMPRESSION_ERROR` |
| 5.1/1–4 idle | DATA / RST / WINDOW_UPDATE / CONTINUATION on idle | 3 timeout, 1 pass | timeout ×3 stays; 5.1/4 **red** (`unexpected_continuation` → `0xD`) |
| 5.4.1, 6.7/3–4 | invalid PING shapes | pass ×4 | **red** — peek ACKs PINGs blind (stream id, length unchecked) or router rejects → `0xD` |
| 5.5/1 | unknown extension frame, then PING | pass | pass |
| 6.1/1, 6.3/1–2, 6.4/1–3, 6.8/1, 6.9/1, 6.9/3, 6.10/3, 7/1–2, 8.2/1 | frame-level errors on stream 0 / wrong lengths / PUSH_PROMISE from client | 11 pass, 3 red | **red** where the router rejects (`0xD`), timeout where it ignores — ~10 flips |
| 6.5/1–3, 6.5.2/1–5 | malformed SETTINGS | pass ×8 | **red** — the peek ACKs or ignores; only the codec validates (`validate_settings/1`) |
| 6.5.3, 6.9.1, 6.9.2 | window-size semantics | 3 red, 3 pass | unchanged — these involve HEADERS, the codec sees them |
| hpack/* | malformed HPACK in the **first HEADERS** | pass ×8 | **red** — `find_authority/2` decodes first; `{:hpack_decode, _}` → `0xD`, and the Huffman crash (§10) closes without GOAWAY, which h2spec accepts |
| generic/*, 8.1.x | request-level | as reverse | as reverse |

Prediction: **forward ≈ 45 + 25 = 70 red**, `[differs-from-reverse]`
on ~25, all in the direction forward-worse, all attributable to the peek
stage. If the measured block is materially smaller, the router is more
permissive than read and most of the block is timeouts; if it is larger,
the peek's PING handling is also wrong. Either outcome decides §3.2-B.

## 10. Blast radius

147 connections, sequential, 3 s per case, ~2½ min for the reverse run
under docker (2026-08-22); the forward run adds 3 s for every new
timeout, so budget **~4 min**. Relay source `127.0.0.3` is IP-authed —
no `AuthRateLimiter` exposure. Every failed case is one
`[Http2Handler] refusing H2 connection` info line. The
`HPAX.Huffman.decode/1` crash is reachable through the peek's decoder
(hpack/5.2 cases): one connection process per case, `error.log` lines
expected — count them and record the number, they are the crash's first
measurement from this door.

## 11. Steps

1. ~~**Fix F13 (§3.2-A)**~~ **Done 2026-08-23.** PINGs and SETTINGS
   answered in wire order by `ack_control_frames_inline/3`; the codec
   takes `prefix_settings_acked: n` and its close summary now exposes
   `client_settings`. Two tests as planned; the raw probe shows the ACK
   before any HEADERS. `mix precommit` green (5733 tests).
2. ~~Re-run the spike's `generic` section~~ **Done: 44 / 44**, origin
   answered 114 requests (the prediction of "4" forgot that most generic
   cases open a stream). Three cases the reverse door FAILS pass here —
   `generic/2/2`, `2/3`, `5/1` — so the first full run will carry
   `[differs-from-reverse]` in the forward-better direction too; §9 did
   not predict that and the full run should say why.
3. ~~Verify the two §4 assumptions~~ **Done.** `getent` is in the h2spec
   image (`docker run --rm --entrypoint getent summerwind/h2spec hosts
   host.docker.internal` → `192.168.65.254`), so no second image is
   needed. `h2spec --help` confirms `-h` is the ONLY host flag: no way to
   separate the connect address from `:authority`, so the native binary is
   refused for `:forward`.
4. ~~`H2specRunner` `:forward` branch, suite file, registry, shell runner
   case~~ **Done**, 41 unit tests.
5. ~~`H2specReport.annotate_with_reverse/3` + tests~~ **Done**, 12 tests.
6. ~~Validity gates + tests~~ **Done**: `H2cPreflight` (11 tests replaying
   every failure shape against a scripted socket) + the origin-survived
   and uniform-timeout gates.
7. ~~First full run~~ **Done. 147: 92 / 54 / 1**, two consecutive runs with
   zero case differences. §9 was off (see §12).
8. ~~Docs~~ **Done**: `CONFORMANCE_TESTING.md` (tenth suite, baseline,
   gates, blast radius), `CONFORMANCE_FINDINGS.md` (F14, F15; F13 updated),
   the tooling research doc (since deleted), §12 below.

## 12. As built

**Baseline 2026-08-23: 147 cases, 92 passed, 54 failed, 1 skipped.** Two
consecutive runs, zero case differences. Nine cases differ from the
reverse baseline (`conformance_h2spec_20260822_121402.json`, 101 / 45 / 1),
all forward-worse; the other 45 reds reproduce exactly, as §9 predicted.
(Re-measured 2026-08-23 after F16–F18 and `4d0d550f`: **106 / 40 / 1**, with
only **4** differing — see the baseline section in CONFORMANCE_TESTING.md.)

### Where §9 was wrong

**Predicted 20–35 forward-only reds and ~70 total. Measured 9 and 54.**
The peek loop's frame router is far more permissive than §9 read it as, and
`refuse_connection/3`'s blanket `GOAWAY(HTTP_1_1_REQUIRED)` — predicted to
give the wrong error code across `4.2`, `4.3`, `5.1/4`, `5.4.1`, `6.x` and
all of `hpack/*` — essentially never fires. Nothing in `hpack/*` flipped,
so the peek's HPACK decode of the first HEADERS is fine; nothing in `6.7`
or `5.4.1` flipped, so the blind PING ACK is not a problem in practice.
The nine are two behaviours: **five blind SETTINGS ACKs** (`6.5.2/1–4`,
`6.9.2/3`), **three ignored connection-level frames that time out**
(`6.9/1`, `6.9.1/2`, `8.2/1`), and `3.5/2` closing on an invalid preface
without a GOAWAY. Recorded as [F15](../CONFORMANCE_FINDINGS.md#f15).

**§3.2-B is therefore NOT called for.** A block of nine, all in one stage
and all shallow, does not justify rewriting `H2HolderCodec`'s state
machine into a deferred-upstream codec. §3.2-A's shape extended — validate
before ACKing, answer the handful of connection-level errors the router
currently drops — covers all nine. That decision is what step 7 existed to
make.

### What the plan did not anticipate at all

**F14: the upstream leg does not agree between the two doors.** Both
suites use an HTTP/1.1 origin, and §5 assumed that made the H2→H1 bridge a
constant. It is not: the reverse door has an explicit carve-out for a
plaintext reverse-site upstream (026 FR-022) and the forward door has
none, so a forward `http://` dial takes h2c prior knowledge and 502s
against an H1-only origin. The first full run died in the preflight
because of it — correctly, which is the gate earning its place on day one.
The runner now pins the tenant's `allowed_outbound_protocols` to
`[http1]` for the run (`Fixtures.with_outbound_protocols_pinned/4`) and
records the pin in `observations.upstream_leg`; the behaviour itself is
[F14](../CONFORMANCE_FINDINGS.md#f14).

**The reverse baseline lookup could not use the probe's rule.** §7 said to
reuse `reverse_baseline/1` verbatim, whose "newest full run" test is
`selection == %{cases: [], exclude: []}`. Every h2spec report written
before `selection` existed has no such key, so the probe's rule treats all
of them as full runs — and the first working comparison ran against a
**ten-case** section report while a 147-case baseline sat next to it.
Candidates are now ranked `{declared full, cases executed, newest}`, so an
undeclared big run beats an undeclared small one.

**The gateway is not the first token of `getent`'s output.** The h2spec
image is amd64 under emulation here, so `docker run` prints a platform
WARNING onto the same stream; the runner takes the first token that parses
as an IP address.

### Deviations from §6

* `opts_from_env/2` was added to the runner and BOTH suite files now use
  it, rather than the forward file duplicating the reverse file's inline
  env mapping. `H2SPEC_SECTIONS` still works; `CONFORMANCE_CASES` wins
  when both are set.
* Reports now carry `"selection"`, which h2spec's never did. Without it the
  Observatory's run-to-run diff compares a section run with a full one, and
  the baseline lookup above has nothing to rank on.
* The uniform-timeout gate lives in `H2specReport.validity_problems/1`
  (pure, replayed against the real reverse baseline in tests), not in the
  runner.

### Blast radius, measured

147 sequential connections, ~3 minutes, 62–86 requests reaching the
origin. One run in four aborted mid-suite with
`dial tcp <gateway>:18081: i/o timeout` — the known Docker Desktop NAT
drop; h2spec's JUnit is all-or-nothing so the run is reported as an error
and re-run. No `error.log` lines: §10 expected `HPAX.Huffman.decode/1`
crashes from the `hpack/5.2` cases through the peek's decoder, and none
occurred — the peek does not decode far enough to reach them.

## 13. Starting a fresh session on this

Read, in this order: this file (§0, §3.3, §6–§9, §11), then
[CONFORMANCE_TESTING.md](../CONFORMANCE_TESTING.md) for the host
prerequisites and the split-horizon and h2spec-CLI facts (the planning
brief that carried them was deleted). The code to copy from is `Http11ProbeRunner`
(forward branch: `resolve_gateway/1`, `relay_bind/2`, `with_origin/5`,
`with_relay/4`, `annotate/4`, `reverse_baseline/1`) and the existing
`H2specRunner`/`H2specJunit`; the tests to mirror are theirs.

Verify before trusting any of it: `git log --oneline -3` (the F13 fix is
`626e9976`), `git status`, and that the proxy on `:8888` is up and was
started with `http11probe` on `SSRF_CONNECT_ALLOWLIST` (`ps eww -o
command= -p $(lsof -t -iTCP:8888 -sTCP:LISTEN) | tr ' ' '\n' | grep SSRF`).

The suite itself is now the reproduction:

```bash
TEST_TENANT_ID=<system-test-tenant-uuid> ./conformance/run_conformance.sh h2spec-forward
```

The two scripts below predate it and are kept because they reproduce the
F13 measurement without any suite machinery:

```bash
elixir scripts/h2_settings_ack_probe.exs
```

must print `[{4,0,0,12}, {8,0,0,4}, {4,1,0,0}]` — the trailing ACK is the
F13 fix. And

```bash
SPIKE_REPORTS=/tmp/h2spec SPIKE_SECTIONS=generic MIX_ENV=dev mix run --no-deps-check --no-start scripts/h2spec_forward_spike.exs
```

must end `44 tests, 44 passed`. With `SPIKE_SECTIONS=` empty it runs all
147 (~4 min) — that is the §9 measurement, and it can be taken before any
runner code exists. The reverse baseline to diff against is
`conformance/reports/conformance_h2spec_20260822_121402.json`
(147: 101 / 45 / 1).

Gotchas already paid for: a run during a proxy restart is uniform `EOF`
(check the log timestamp); `--add-host` needs the gateway resolved from
inside a container, not `host-gateway`; the h2spec image is amd64 under
emulation here and that is fine; the MCP session defaults to the customer
tenant — fixtures go to the System Test tenant via `TEST_TENANT_ID`;
`config/*.exs` edits 500 the running dashboard until the user restarts.
