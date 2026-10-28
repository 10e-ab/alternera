# Plan — `http-garden-forward`

> **Status of this document:** a dated decision record (2026-08-22). The
> suite was built the same day; §12 records where the build departed from
> the plan. The operator documentation is
> [CONFORMANCE_TESTING.md](CONFORMANCE_TESTING.md); code and docs cite this
> file by section number for the reasoning behind specific choices.

Date: 2026-08-22. Answers the planning brief (since deleted). The model is
[HTTP_GARDEN_PLAN.md](HTTP_GARDEN_PLAN.md): §0 is the decision table,
§12 is where the build disagrees with it.

Facts marked **(verified)** were read in this tree on 2026-08-22 or
measured on this machine; **(predicted)** means "replace with the first
baseline". Two of the handoff's assumptions did not survive verification
(§3, §4) and both change the design, so read §0 before the brief.

## 0. Decisions in one screen

| # | Question | Decision |
|---|---|---|
| 1 | Identity on `:8888` | **A source-bound loopback relay inside the runner's BEAM.** The driver container keeps talking to `host.docker.internal:<relay port>`; the relay dials `127.0.0.1:8888` **from `127.0.0.3`**, which `system_test/setup_tenants.exs` already binds to the System Test tenant's IP-authed proxy user **(verified)**. No new auth resource, no JSON:API on `ProxyUser`, no Python on the host, no compose port publishing. §2 |
| 2 | Which tenant | **System Test** (`TEST_TENANT_ID`, exactly as the reverse suite). Attribution is proven by a real request in preflight, not assumed from config. §2.3 |
| 3 | Reaching the echo | **Not a pipeline.** A transforming pipeline makes the forwarder **rebuild the header block from its parsed view** **(verified)**, which erases the five findings the suite exists to measure. Instead `a` resolves to loopback on the proxy host (`/etc/hosts`), the echo is published on **`127.0.0.1:80`**, and `a` is on the SSRF allowlist. Corpus bytes stay identical to the reverse suite. §3 |
| 4 | Why not a parameterised `Host` | The garden's own quirk probes hard-code `Host: a` **(verified)**; on the forward path they would all 502 and quirk normalisation would degrade to defaults. §3.2 |
| 5 | Runner | **Shared `HttpGardenRunner` behind `listener: :reverse \| :forward`** (the Autobahn `:role` precedent). Per-listener: suite id, fixture stack, echo publish port, the port in `external-services.yml`, report target, and the §7 annotation. §5 |
| 6 | Expected failing set | 11 reverse reds stay red; **5 new reds** (`trophy/14`, `trophy/20`, `trophy/06`, `ours/space-before-colon`, `ours/tab-first-header`); `ours/absolute-form-foreign` flips to red **and is correct**. Quirks lose the `X-Forwarded-*` trio. §6 |
| 7 | Blast radius | One-request preflight cannot trip `AuthRateLimiter` (10 failures / 60 s); `SelfLoopGuard` clear (port 80); SSRF needs the allowlist entry; same pool code as the reverse run; ~170 recorded exchanges in System Test, zero pipeline executions. §8 |
| 8 | `[differs-from-reverse]` | Read the **newest `conformance_http-garden-reverse_*.json`** in the reports dir (`Conformance.report_file_regex/1`, no database), annotate per case id in a pure `HttpGardenReport` function, degrade to "no reverse baseline" in `observations`. §7 |
| 9 | New prerequisites | `/etc/hosts` line, port 80 free, SSRF allowlist entry, loopback alias `127.0.0.3` (macOS). Each is checked by preflight with a pointer, like `http_garden_prepare.sh`. §9 |

## 1. What the forward suite measures

The same 53 payloads, the same references, the same judge — through the
**forward proxy on `:8888`**, which is reached by a different parser. The
reverse listener runs `ReverseProxy.Ingress` (`:erlang.decode_packet`,
strict) **in front of** `Http1Head`; the forward port runs only the lenient
front-door peek (`peek_request_headers/1`, colon-less lines DROPPED, only a
version-less or bare-LF request line fatal **(verified)**) and then the same
`H1PoolForwarder`. So everything framing-related should behave identically
and everything head-grammar-related should be more lenient — and "more
lenient, forwarded verbatim" is the shape every High-risk garden trophy has.

## 2. Identity — the relay

### 2.1 Why a relay and not the handoff's four options

The driver must stay in a container (the garden addresses references by
compose-bridge IP, which macOS cannot route), and a container reaching
`host.docker.internal` arrives at the proxy as `127.0.0.1` — the customer tenant's IP.
Changing the **source** address of the proxy-facing connection is the whole
problem, and the runner's BEAM is already sitting on the host with
`:gen_tcp`:

```
driver (container) ──► host.docker.internal:18888   LoopbackRelay (runner BEAM)
                                                       └─► 127.0.0.1:8888  from 127.0.0.3
```

| option | cost | why not |
|---|---|---|
| host-side driver (handoff #1) | `docker` SDK + `pyyaml` on the host (`targets.py` enumerates containers at import time, even for external services **(verified)**), compose port publishing, a `source_address` wrapper | three new host dependencies for one socket option |
| JSON:API on `ProxyUser` (#2) | product auth surface for a test | policies to think through; wrong reason |
| manual prerequisite (#3) | operator binds an alias | **this is what the relay reduces to** — and the alias is already a system-test prerequisite |
| customer-tenant attribution (#4) | none | that tenant has 33 enabled pipelines **(verified via MCP)** — a naive run would measure *those* |

### 2.2 `AlterneraProxy.Conformance.LoopbackRelay`

Pure `:gen_tcp`, ~100 lines, unit-tested against a local echo:

* `start_link(listen: {bind_ip, port}, connect: {ip, port}, source_ip: ip)`;
  one acceptor, one process per connection.
* Verbatim splice in both directions. **No parsing, no buffering, no
  timeouts** — the garden closes its own connections.
* Half-close is propagated: `tcp_closed` on one side ⇒
  `:gen_tcp.shutdown(other, :write)`; both sides closed ⇒ exit. The garden's
  `roundtrip()` reads to a silence window, not to a close, so this only
  matters for the canary and the close-on-error cases — but a relay that
  drops a FIN would turn `refused` into `silent`.
* Bind address: `127.0.0.1` on macOS (Docker Desktop delivers
  `host.docker.internal` to the host's loopback — the reverse run's
  `X-Forwarded-For: 127.0.0.1` is the measurement); `0.0.0.0` on Linux,
  where `--add-host=host.docker.internal:host-gateway` arrives on the
  docker bridge. Same `:os.type()` branch `docker_run_args/3` already has.
  **Spike item §10.4** — the proxy listens on `0.0.0.0`, so the reverse run
  does not prove a loopback-bound listener is reachable.
* Source `127.0.0.3` by default, `HTTP_GARDEN_SOURCE_IP` to override; on
  Linux the whole `127/8` is loopback without an alias.

Added latency is microseconds against a 1.0 s per-recv window; the proxy
already sits behind Docker Desktop's own vpnkit hop in the reverse suite.

### 2.3 Preflight is a request, not a lookup

Before compose is touched: one `GET / HTTP/1.1\r\nHost: a\r\n\r\n` through
the relay, and the answer decides:

| answer | meaning | message |
|---|---|---|
| `200` whose body echoes the request | identity, DNS, SSRF, self-loop all good | proceed |
| `407` | `127.0.0.3` is not bound to a proxy user | "run `mix run system_test/setup_tenants.exs` and `sudo ifconfig lo0 alias 127.0.0.3 up`" |
| `429` | rate-limited from an earlier failure | "wait 60 s" |
| `502`/`403` | SSRF block or `a` unresolved | "add `a` to the SSRF allowlist / `/etc/hosts`" (§9) |
| `200` from something other than the echo | a mock in the tenant answered | "tests/mocks in the System Test tenant intercept `a`" |

The `407` row is also the lockout guard (§8): the limiter blocks after ten
failures, a preflight makes one.

## 3. Reaching the echo — the pipeline is out

### 3.1 What a pipeline does to the bytes (the finding that changed the plan)

`H1PoolForwarder.run_rule_engine/2` → `{:transformed, parsed}` →
`rule_request_to_h1_parsed/2` walks `parsed.headers` (the **parsed** pairs,
colon-less lines already dropped), re-emits them with original casing and
**rebuilds `headers_block`** (`rebuild_headers_block/1`) **(verified,
[h1_pool_forwarder.ex:1389](../lib/alternera_proxy/proxy/streaming/h1_pool_forwarder.ex#L1389))**.
`rewrite_host` always changes the `Host` value, so it is always
`:transformed`. On the wire, for every case:

* `trophy/14` colon-less line — **gone** (the finding was "present on the wire")
* `ours/obs-fold` — continuation line gone or joined
* `trophy/06` `\x85` name, `trophy/20` NUL line — dropped by the parse
* duplicate headers — deduplicated by the `seen` set
* header order — preserved, but from the parsed list

That is the **canonicalising** behaviour CONFORMANCE_FINDINGS.md says would
be safe — and measuring it instead of the bare path would make the forward
suite report the parser as *stricter* than the reverse one. (A later
`http-garden-forward-pipelines` variant that measures exactly this is a
reasonable idea; it is not this suite. Parked, §11.)

### 3.2 Why not change the corpus `Host`

`Host: 127.0.0.1:56062` would route with no pipeline, no DNS and no allowlist
change — and every trophy is authored with a literal `Host: a` (the corpus
interpolates `@host` in exactly one place, the canary **(verified)**), so
the rewrite is ~50 string edits plus a snapshot test. That is survivable.
What is not: `probe_quirks.py` hard-codes `Host: a` in every probe
**(verified)**, `requires_specific_host_header` is forced `false` by our
driver, and a forward request for `a` dials `a:80` and 502s — every probe
degrades to its default and the quirk normalisation that makes the
comparison fair is lost for us alone.

### 3.3 DNS + port 80 + allowlist

So `a` must resolve on the proxy host, and the proxy will dial `a:80`:

1. `/etc/hosts`: `127.0.0.1 a`. Same class of one-time step as the
   loopback aliases; this machine already carries `erp.local` and
   `dev.local` the same way **(verified)**. Erlang's resolver consults
   `/etc/hosts` by default — **spike item §10.2**.
2. Echo container published as `-p 127.0.0.1:80:56062` (port 80 is free
   here **(verified)**; Docker Desktop binds it without sudo). Preflight
   refuses when 80 is taken.
3. SSRF: `SsrfProtection.validate_connection/3` checks the **hostname**
   against `ssrf_connect_allowlist` first and only then resolves
   **(verified)**; `a` resolves to loopback and would be blocked. The entry
   has to be added by the operator — it is config, not a fixture:
   * `config/dev.exs:19` `ssrf_connect_allowlist: ["localhost", "127.0.0.1", "a"]`
     — the line exists precisely "so the load/system test suites work"; or
   * `SSRF_CONNECT_ALLOWLIST=localhost,127.0.0.1,a` when starting the server.

   **Your call, not the plan's.** The preflight detects the block and
   names both. Never widen the allowlist in `runtime.exs` defaults.

`SelfLoopGuard` matches the reverse ports only on loopback hosts and the
forward port by number; `a:80` is neither **(verified)**. The H1 pool key
includes the tenant, so nothing is shared with the customer tenant's pooled connections.

## 4. Tenant fixtures — almost none

`Fixtures.with_protocols(api, log, [:http1], [:http1], …)` only. No reverse
site, no `reverse_proxy_enabled` flip, no pipeline, no proxy user. The identity
and the echo route are **prerequisites verified by preflight** (§2.3),
which is the handoff's option 3 — chosen deliberately because the
prerequisite already exists for the system tests, and a suite that creates
auth fixtures in a real tenant is a worse trade than a suite that checks
for them.

What the System Test tenant must NOT have during a run: enabled pipelines
matching `a` (they would re-serialise, §3.1) and mocks/tests for
`http://a/…`. `system_test` bootstrap resets the tenant per file, so this
is a transient hazard; the preflight's "200 but not the echo" row catches
the mock case, and the runner lists enabled pipelines via
`/tenants/:id/pipelines` and **warns** (does not refuse) when any
exist.

## 5. Runner shape

`HttpGardenRunner` gains `listener: :reverse | :forward`:

| | `:reverse` (today) | `:forward` |
|---|---|---|
| `suite_id/1` | `http-garden-reverse` | `http-garden-forward` |
| `opts_from_env/2` | `CONFORMANCE_REVERSE_HTTP_PORT` | `PROXY_HOST`/`PROXY_PORT` (8888), `HTTP_GARDEN_RELAY_PORT` (18888), `HTTP_GARDEN_SOURCE_IP` (127.0.0.3) |
| fixtures | reverse flag → protocols → site → echo → compose | protocols → **relay → echo(:80) → preflight** → compose |
| `external_services_yaml/1` port | reverse port | relay port |
| `target` in report | `host.docker.internal:8080` | `127.0.0.1:8888 via relay from 127.0.0.3` |
| echo publish | `127.0.0.1:56062` | `127.0.0.1:80` (container side unchanged) |
| after parse | — | §7 annotation |

Everything else — docker/compose plumbing, corpus writing, driver args,
timeout handling, partial-result recovery, report shape — is untouched.
`suite_id/0` becomes `suite_id(:reverse)`; the existing runner test and
suite script follow. `HttpGardenCorpus` and `driver.py` do not change.

The Observatory side is one registry entry (`requires: [:docker]`, target
"forward proxy port, vs reference transducers") and a `run_conformance.sh`
case; `TestWorker` already sets `TEST_TENANT_ID`, `PROXY_HOST`/`PROXY_PORT`
from the target.

## 6. Expected failing set (predicted)

**Stay red, shared code** — the 11 in the reverse baseline. F1/F2 chunk and
`Transfer-Encoding` cases live in the forwarder; `trophy/10` bare CR,
`ours/obs-fold` and `ours/version-1-32` are forwarded verbatim by the same
send path; `trophy/16-bare-lf-head` stays `alone-strict` because
`malformed_first_line?/1` is the forward path's first check too
**(verified)**.

**New red — the five the suite exists for:**

| case | reverse | forward (predicted) | tag |
|---|---|---|---|
| `trophy/14-colon-less-line` | `400` | forwarded; line dropped from our parse, present on the wire | `alone-lenient` |
| `trophy/20-nul-header-line` | `400` | forwarded verbatim | `alone-lenient` / `invalid` |
| `trophy/06-high-byte-header-name` | `400` | forwarded verbatim | `invalid` |
| `ours/space-before-colon` | `400` | forwarded; read as `Content-Length: 34` | `alone-lenient` |
| `ours/tab-first-header` | `400` | forwarded; read as `Content-Length: 1` | `alone-lenient` |

**Flips and is correct:** `ours/absolute-form-foreign`
(`GET http://elsewhere.example/x` + `Host: a`). A forward proxy routes by
the request-target's authority (RFC 9112 §3.2.2), `upstream_target/3`
does exactly that **(verified)**, `elsewhere.example` does not resolve →
`502` → `alone-strict` + `[differs-from-reverse]`. Record it as a
deliberate difference in the baseline, the way `trophy/16` is.

**Same verdict, different reason:** `trophy/07` NUL-in-Host
(`google.com\0.kallus.org`) and `probe/missing-host` — refused on both
doors (`421`/`400` there, DNS failure/no target here).

**Quirks block:** `added` loses the `X-Forwarded-*` trio
(`reverse_apply_forwarded_headers` is reverse-only **(verified)**);
`removed` becomes `@upstream_strip_request_headers` (the proxy-auth
family); `Connection` still not stripped — and on a **forward** proxy
that is the RFC 9110 §7.6.1 MUST, so F6 gets its second, louder case.

**Anything else that carries `[differs-from-reverse]` is the output of the
first run.**

## 7. `[differs-from-reverse]`

* Source: the newest file matching
  `Conformance.report_file_regex("http-garden-reverse")` in the same
  reports dir — no database, works in the runner bundle, and the file
  carries `selection`, so a subset reverse run is compared only on the
  cases it executed.
* `HttpGardenReport.annotate_with_reverse(cases, reverse_report)` — pure,
  unit-tested: for every case id present in both, if `status` differs **or
  the leading tag differs**, prepend `differs-from-reverse` to `tags` (the
  detail already renders tags as `[tag] …`). Passes get it too: a case red
  on the reverse door and green here is exactly as interesting.
* `observations.reverse_baseline` = `%{report: path, started_at, cases:
  n, compared: n, differing: [ids]}` or `%{missing: true}`. Counts in
  `summary` are unaffected — the annotation never changes a verdict.

## 8. Blast radius on the forward path

| surface | exposure | mitigation |
|---|---|---|
| `AuthRateLimiter` (10 failures/60 s, per source IP) | every `407` counts | preflight is one request; on `407` the run aborts before the corpus, so a misconfigured box costs one failure, never a lockout |
| SSRF | every dial of `a` | allowlist entry (§3.3); preflight names it |
| `SelfLoopGuard` | `a:80` | clear |
| H1 pool (System Test tenant, pool size 4) | poisoned pooled upstream connections | identical code to the reverse run; the per-case canary reports `[poisoned]` |
| recordings | ~53 cases + ~53 canaries + ~15×1 probes ≈ 170 exchanges attributed to "System Test User", failure rows for 400/502 | none needed — that is the tenant's purpose |
| pipeline executions | none | no pipeline (§3) |
| head limits | `431` on >100 header lines | no corpus case is a head bomb |

## 9. Prerequisites (operator, one-time)

1. Garden images — `./conformance/http_garden_prepare.sh` (already done here).
2. `sudo ifconfig lo0 alias 127.0.0.3 up` (macOS; present here **(verified)**)
   and `mix run system_test/setup_tenants.exs` (binds it to System Test).
3. `/etc/hosts`: `127.0.0.1 a`.
4. `a` on the SSRF allowlist (§3.3) — server restart if via env.
5. Port 80 free on the proxy host.

Preflight checks 2–5 in order and refuses with the matching line above.
`CONFORMANCE_TESTING.md` gets a "forward" prerequisites block next to the
reverse one.

## 10. The spike — run before building

No Elixir; every step proves one §0 row. Steps 1 and 2 need sudo/config
and are the user's.

1. `sudo sh -c 'echo "127.0.0.1 a" >> /etc/hosts'`; add `a` to the
   allowlist; restart the proxy.
2. Echo on 80:
   `docker run --rm -d --name garden-echo-spike -p 127.0.0.1:80:56062 -v "$PWD/conformance/vendor/http-garden/tools:/garden/tools:ro" garden-tools python3 /garden/tools/echo_server.py 0.0.0.0 56062`
3. Origin-form from the System Test identity:
   `printf 'GET / HTTP/1.1\r\nHost: a\r\n\r\n' | nc -s 127.0.0.3 127.0.0.1 8888`
   — expect the echo's `200` carrying our emitted request (§0 rows 1–3 in
   one shot: identity, DNS, SSRF, self-loop). `407` ⇒ row 1 is wrong; a
   proxy `502` ⇒ row 3's allowlist.
4. Then `trophy/14` the same way
   (`'GET / HTTP/1.1\r\nHost: a\r\nno-colon-here\r\n\r\n'`) and
   `ours/space-before-colon`: the echoed bytes either contain the
   colon-less line or §6's headline prediction is wrong **before** anything
   is built.
5. Relay reachability from a container (row 1's bind-address question):
   a 15-line Python relay on the host bound to `127.0.0.1:18888` dialing
   `127.0.0.1:8888` from `127.0.0.3`, then from the garden network
   `docker run --rm --network http-garden_default garden-tools python3 -c '…connect(("host.docker.internal",18888))…'`.
   If loopback is unreachable, the relay binds `0.0.0.0` on macOS too.

### 10.1 Results — run 2026-08-22, every row confirmed

Prerequisites applied by the operator: `/etc/hosts` `127.0.0.1 a`, `a` on
the SSRF allowlist, proxy restarted. Echo published `127.0.0.1:80:56062`
without sudo (Docker Desktop). Sender: a 15-line Python script binding the
source address and reading to a 1 s silence window, i.e. the garden's own
`roundtrip()` shape.

| step | sent from `127.0.0.3` to `127.0.0.1:8888` | echo returned | §0 row |
|---|---|---|---|
| canary | `GET / HTTP/1.1` + `Host: a` | `200`, body = our request, byte for byte | 1 (identity: not `407`), 3 (DNS, SSRF, self-loop) |
| `trophy/14` | + `no-colon-here` line | **line present on the wire** | 6 |
| `ours/space-before-colon` | `Content-Length : 34` + smuggled `GET` | header forwarded verbatim; the proxy read **CL=34**, forwarded 34 body bytes, then answered `400` to the leftover `\n` as a new request — the desync, live | 6 |
| `ours/tab-first-header` | `\tHost: a` + `Content-Length: 1` | forwarded verbatim, CL honoured | 6 |

Relay reachability (row 1's open question): a loopback-bound relay
(`127.0.0.1:18888`, dialing `127.0.0.1:8888` from `127.0.0.3`) was reached
from a container on `http-garden_default` via `host.docker.internal`; the
relay saw the container arrive as `127.0.0.1`, the proxy saw `127.0.0.3`,
the echo answered. **Bind `127.0.0.1` on macOS stands; `0.0.0.0` only on
Linux.** Close propagation worked with a plain `shutdown(SHUT_WR)` on EOF.

Not checked by the spike: that the recorded exchanges landed in the System
Test tenant (the `200` proves IP auth succeeded; the tenant follows from
`setup_tenants.exs` binding `127.0.0.3`). The suite's preflight uses the
tenant-scoped API key, so the first real run settles it.

## 11. Parked

* **`http-garden-forward-pipelines`** — the same corpus through a tenant
  with one transforming pipeline, to measure the re-serialising path §3.1
  describes. Cheap once this suite exists (a pipeline fixture via
  `/tenants/:id/pipelines`); a different finding class.
* Forward **TLS leg** (`:8888` with a client cert) and **CONNECT-MITM**
  inner H1 — reach the same forwarder through `SecureIngress`; the
  identity is a cert, not an IP, so the relay would carry TLS. Not before
  the plain door is baselined.
* Merging the two garden suites into one differential run — still cheap
  later; everything but the registry entry and the fixture stack is
  shared.

## 12. As built, 2026-08-22

Built the same day, after the §10 spike. §0 survived; the deltas:

| § | plan | as built |
|---|---|---|
| 2.2 | relay `start_link` | `LoopbackRelay.start/1` (unlinked) in the runner: a listen failure must come back as `{:error, …}`, not as an exit signal into the script. `exit_on_close: false` on BOTH sockets turned out to be the half-close contract — OTP's default closes the local socket on the peer's FIN, which would drop a response sent after a client half-close. A `:normal` stop does not travel over links, so connections also monitor the relay. |
| 3.3 / 8 | "await the port" | **await the echo.** Docker's userland forwarder accepts on the published port ~1 s before the container process listens; the first real run's preflight dialed into that window and got a `502` from the proxy. The runner now sends the canary to the echo directly until a `200` comes back (both listeners). |
| 7 | newest reverse report | newest **full** reverse report, falling back to the newest subset; the legacy `http-garden` id counts, because the only full baselines existed under it. The first run compared against a 3-case subset and annotated nothing. |
| 4 | warn on enabled pipelines | as planned (`/tenants/:id/pipelines?filter[enabled]=true`), warning only. |
| 5 | `listener:` option | as planned; `suite_id/1`, `our_port/1`, `echo_host_port/1`, `classify_preflight/2`, `reverse_baseline/1` public for tests. Driver, corpus, image, prepare script untouched. Per-case `tags` now also written to the report JSON (older reports fall back to the `[tag]` detail prefix). |

**Baseline:** 53 cases, 38 / 15 / 0, ~8 min, zero canary
failures, identical failing set across two full runs; the second run's
`[differs-from-reverse]` set is exactly the four new reds — recorded in
CONFORMANCE_TESTING.md. (The baseline picker initially chose the legacy-id
report over a newer one because it sorted by file NAME; it now sorts by the
timestamp in the name.) Against §6: the 11 shared
reds held; `trophy/14`, `trophy/20`, `trophy/06` and
`ours/space-before-colon` went red as predicted (the last one as **silent**,
not forwarded: the corpus case carries no body, so the proxy waits for the
34 bytes it believes are coming — a better finding than the prediction).
Two misses, both corpus facts rather than design: `ours/tab-first-header`
has no `Host` (refused on both doors), and `ours/absolute-form-foreign` is a
tied pass (haproxy refuses too), not `alone-strict`.

**A finding the matrix could not show:** recording the `\x85` header name
raises `DBConnection.EncodeError`, which `RecordingRetry.classify/1` treats
as transient — the batch retries once a second, forever
(CONFORMANCE_FINDINGS.md F8). The reverse door never got that far. Fixed
the same day: encode errors classify as poison, and every recording buffer
now bounds retry by age (`:recording_retry, max_age_ms`).

**Reverse regression:** a full `http-garden-reverse` run on the refactored
runner (same evening) gave 42 / 11 / 0 with the identical failing set —
the `:listener` split changed nothing on the door that was already
baselined.

**Operator steps that were actually needed on this machine:** the
`/etc/hosts` line and the allowlist entry. `127.0.0.3` was already bound;
port 80 was free; Docker Desktop published 80 without sudo.
