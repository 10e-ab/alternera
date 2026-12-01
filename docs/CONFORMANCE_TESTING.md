# Protocol conformance testing

AlterneraProxy runs external, off-the-shelf protocol-conformance suites
against a live instance and records them in the Observatory as runs of type
**Conformance** — a third run type next to System Tests and Load Tests.

A conformance run is a dashboard, not a gate. The suite is somebody else's
assertions about the protocol (RFC 7540 for h2spec, RFC 6455 for
Autobahn) or about TLS practice (testssl.sh); a red case is a finding
to triage, and the signal that matters is **how the failing set moved since
the previous run**. The UI therefore shows the per-case matrix grouped by
spec section and a `+N new / −M fixed` diff, and a run's status is simply
`passed` (no red cases) or `failed` (some red cases) — nothing downstream
consumes it.

## Suites

| Suite | What it checks | Target | Runner |
|---|---|---|---|
| `h2spec-reverse` | HTTP/2 (RFC 7540) + HPACK (RFC 7541), `--strict` | the **TLS reverse listener** (`:8443` by default) | `h2spec` binary on PATH (`brew install h2spec`; baked into the release runner bundle) or `docker run summerwind/h2spec` |
| `h2spec-forward` | the same 147 assertions over **h2c prior knowledge**, each case annotated with what the reverse listener did (`[differs-from-reverse]`) | the **forward proxy** (`:8888`), reached through a source-bound relay | `docker` only (below), plus host prerequisites |
| `autobahn-server` | WebSocket (RFC 6455) + permessage-deflate (RFC 7692), ~500 cases — our **server** role | the **plain reverse listener** (`:8080` by default) | `docker run crossbario/autobahn-testsuite` (**docker only**) |
| `autobahn-client` | the same suite against our **upstream client** role | the same listener, with the fuzzer as the upstream | same image, two containers |
| `testssl-ingress` | TLS configuration: protocols, ciphers, key exchange, certificate, known vulnerabilities | the **secure ingress on the proxy port** (`:8888`) | `testssl.sh` on PATH (baked into the release runner bundle) or `docker run ghcr.io/testssl/testssl.sh:3.2` |
| `testssl-reverse` | the same scan, plus HTTP response headers and whether the listener serves its certificate **chain** | the **TLS reverse listener** (`:8443`) | same |
| `http11probe-reverse` | HTTP/1.1 against what RFC 9110/9112 **require**: 213 raw payloads over compliance, request smuggling, malformed input, normalization and connection handling, scored per test | the **plain reverse listener** (`:8080`), forwarding to a never-refusing origin | `docker` + a one-time `./conformance/http11probe_prepare.sh` |
| `http11probe-forward` | the same normative corpus through the **forward proxy port**, each case annotated with what the reverse listener did (`[differs-from-reverse]`) | the **forward proxy** (`:8888`), reached through a source-bound relay | same, plus host prerequisites (below) |
| `http-garden-reverse` | HTTP/1.1 request parsing and forwarding, **differentially** against haproxy, nginx and pound: what did each proxy *emit* for the same bytes? | the **plain reverse listener** (`:8080`) | `docker` + a one-time `./conformance/http_garden_prepare.sh` |
| `http-garden-forward` | the same corpus through the **forward proxy port**, which runs only the lenient head parser; every case is annotated with what the reverse listener did (`[differs-from-reverse]`) | the **forward proxy** (`:8888`), reached through a source-bound relay so the run is attributed to the test tenant | same, plus host prerequisites (below) |

The two HTTP/1.1 tools are deliberate halves of one question. The garden
asks *"are we the odd one out among four proxies"* and is green whenever
all four are wrong together; Http11Probe asks *"does this obey RFC
9110/9112"* and does not care what anyone else does. Where they disagree
is the most interesting output either of them has —
[CONFORMANCE_FINDINGS.md](CONFORMANCE_FINDINGS.md) records four such
cases.

Still unmeasured by any suite: the **response direction** (the status line
we emit, chunked responses, HEAD, 304, trailers, and what we forward when
an *upstream* answers malformed). Both HTTP/1.1 suites drive the request
side only.

### Why http11probe needs its own origin, and why that origin never refuses

Every other suite can point at whatever the proxy already forwards to.
This one cannot, because its verdicts are about **who refused** — and in a
proxy chain the refusal can come from either end.

Measured on 2026-08-23, with an origin that served the probe's routes
correctly but rejected malformed requests the way a real server does:
**eleven cases scored as the proxy's pass because the ORIGIN answered
`400`** to bytes the proxy had forwarded. Obsolete line folding,
`Content-Length: +5`, `Host: a:8080/path`, a bare CR in a header value, a
NUL in a header value, comma-joined `Host` headers — three of them open
garden findings by name. A suite scored that way grades whoever is
strictest in the chain.

So `AlterneraProxy.Conformance.ProbeUpstream` implements the probe's
four-route contract (`/echo`, `/cookie`, POST-echo, `OK`) and **answers
`200` to everything it can read**. The only way a "400 or close" case goes
green is the proxy refusing. Two consequences to know when reading a run:

  * Every response is stamped `Server: http11probe-upstream`, so each case
    is tagged **`forwarded`** (the origin answered — we passed these bytes
    through), **`refused`** (we answered), **`mixed`** (a multi-step case
    where one step reached the origin and another did not) or
    **`silent`**. A red `forwarded` case and a red `refused` case are very
    different defects.
  * When the origin cannot frame a request it answers `200` and closes,
    rather than guess and corrupt the next case on the proxy's pooled
    connection. The probe credits a close as a correct outcome, so those
    passes are tagged **`origin-unframed`** and listed in
    `observations.origin_unframed`. In the baseline that is five cases,
    all of them F1 shapes: the pass was earned by the fixture, not by us.

### Four ways a run refuses to be recorded

All four are ways a run looks clean while measuring nothing, and the last
one is the one that surprised us:

  * the **origin** ever answered 4xx/5xx — the fixture refused something,
    so the run grades its strictness rather than ours;
  * the **origin died** mid-run — every later case becomes a `502` the
    proxy produced, which reads like a wall of findings and is not one;
  * more than five cases could not be **executed** at all;
  * more than a quarter of executed cases got **no response**, or the
    end-of-run canary no longer reaches our origin — **the target stopped
    answering**.

That last gate exists because of a measured near-miss. A run taken while
the target was being recompiled scored **129 / 30 — better than the true
121 / 38** — because this corpus credits "closed without a response" as a
correct refusal, so a broken target looks like a strict one. It had 95
silent cases where a healthy run has 10. Every healthy run recorded so
far, at both doors, sits at 10–11; the gate is at 25% of executed cases
and is skipped for selections under 20 cases, where an all-silent run
(two hang cases, say) is perfectly normal.

The suite also re-runs the reachability canary **after** the 213 cases,
not just before: the preflight only proves the chain worked when the run
started.

### The garden is not like the others

h2spec, Autobahn and testssl assert. The HTTP Garden
(https://github.com/narfindustries/http-garden) *compares*: it sends a
payload through several proxies to an echo server that answers with the raw
bytes it received, so you see what each proxy actually put on the wire, and
where they disagree.

A red case therefore means "every other proxy did something else here", not
"you violated a MUST". That is a weaker claim and a more useful one — the
payloads are real smuggling bugs found in shipping proxies, and being the
odd one out on one of them is exactly the position from which desync
attacks work.

Three consequences worth knowing before reading a run:

  * **The references are not a monolith.** In the first baseline they
    disagreed with *each other* on 30 of 53 cases. `observations.
    reference_disagreements` counts that; where it is high, "we agree with
    haproxy" is a weak green and the raw bytes in the case detail are the
    real evidence.
  * **Agreeing with the strict references is never a finding.** The verdict
    is largest-cluster, so refusing a malformed request while lenient
    proxies forward it passes.
  * **The case matrix is not the whole run.** See "Reading an http-garden-reverse
    run" below — the first real finding it produced was invisible in it.

### Why Autobahn is two suites

Autobahn tests one side of a connection at a time, and a proxy has two.
`fuzzingclient` drives our server role; `fuzzingserver` + `testeeclient`
drives the leg we dial upstream. Their failing sets are unrelated, so they
are separate suites with separate run-to-run diffs rather than one suite
with a mode flag.

```
autobahn-server   wstest fuzzingclient ─ws─► reverse :8080 ─► Bandit WebSocket echo (in process)
autobahn-client   wstest testeeclient  ─ws─► reverse :8080 ─► wstest fuzzingserver :9001
```

`WebSocketRelay` copies bytes verbatim, so the fuzzer never sees a frame
the proxy composed. What the suite actually measures is the 101 handshake
(does `Sec-WebSocket-Extensions` survive, so compression is negotiated end
to end), the relay's **closing** behaviour — Autobahn scores every case
twice and `behaviorClose` is the only WebSocket semantics the proxy owns —
and that a malformed frame never takes the relay or
`WebSocketFrameRecorder` down.

Two fixture details are load-bearing:

- The inbound upstream is an **in-process Bandit echo**, not Autobahn's own
  `wstest -m echoserver`, because `echo.py` sets no
  `perMessageCompressionAccept` and would mark all ~200 compression cases
  `UNIMPLEMENTED`.
- The `autobahn-client` site sets `host_header_policy: rewrite`. Autobahn's
  Twisted server refuses the upgrade with `400 missing port in HTTP Host
  header … and server runs on non-standard port 9001` unless the `Host` it
  receives names its own port. `autobahn-server` keeps the default
  `preserve`, so the default path stays the one under test.

**Autobahn is docker-only.** The image is Python 2.7 on PyPy with a
vendored wheel, so unlike the h2spec binary it is not baked into the
release runner bundle; the Observatory greys the suite out where docker is
absent. On Apple silicon the image runs under emulation (it is amd64
only), which is slower but works.

### Why h2spec is two suites

h2spec derives `:authority` from the host it connects to, so pointing it
straight at the forward proxy port would make every request target the
proxy itself. `h2spec-reverse` therefore creates a **reverse
site** for the run (hostnames `localhost` and `host.docker.internal`, a
throwaway self-signed certificate) whose upstream is an in-process Bandit
server answering `200 OK` to everything, runs h2spec against `:8443`, and
deletes the site and certificate afterwards. The plain `:8080` reverse
listener has no h2c prior-knowledge path, so TLS is the only target there.

`h2spec-forward` reaches the forward port anyway, with the **split-horizon
naming** the two Http11Probe suites already use: one name, one port, two
addresses — h2spec dials it and reaches the relay, the proxy resolves it
and reaches the origin. It shares the probe suite's `/etc/hosts` line and
SSRF allowlist entry, on port `18081` rather than `18080` so the two can
run back to back.

That matters because the forward door is **not** the same code. A forward
H2 connection first meets the HEADERS **peek loop**
(`Http2Handler.attempt_streaming_forward/4`), a second, minimal H2
endpoint that exists to find the `:authority` before the codec can be
started — so every frame sent *before the first HEADERS* is answered by
the peek, not by `H2HolderCodec`. The reverse door has no such stage. The
diff between the two baselines is therefore the peek loop, and that is the
suite's whole reason to exist. Plain h2c, h2c inside the TLS leg and the
CONNECT-MITM inner H2 all share that entry, so what the suite finds
applies to all three.

**`h2spec-forward` is docker-only.** h2spec has exactly one host flag
(`-h`), which is both the address it connects to and the `:authority` it
sends — and the split horizon needs that one name resolved two different
ways. A native binary on the host would resolve it to the origin and
measure the origin while calling it the proxy, so the runner refuses
`H2SPEC=<path>` for the forward listener rather than producing a number.

Consequences (reverse suite):

- The target must have the reverse proxy enabled
  (`ALTERNERA_REVERSE_PROXY_ENABLED=true` + the `:reverse_proxy` licensed feature).
  The runner flips the System Test tenant's `reverse_proxy_enabled` on for
  the run and restores it.
- **Local target only.** The proxy dials the suite's upstream back on
  `127.0.0.1`, so conformance runs are refused for remote Observatory
  targets.
- Fixtures are created with the target's **system** API key in the
  **System Test** tenant (no third credential).

### Why testssl is two suites, and why there is no mTLS suite

The two TLS endpoints are different endpoints: different certificates,
different ALPN (`http/1.1` [+ `rpsr/1`] on the ingress, `h2, http/1.1` on
the reverse listener), different session-ticket policy, different
fixtures. Their failing sets are unrelated, so each gets its own
run-to-run diff — the same reasoning as Autobahn's two roles.

There is deliberately **no mTLS suite**, despite features 028/029/030
having built an entire client-certificate surface:

- testssl's `--mtls` only adds `-cert` to its `openssl s_client`
  invocations. The socket-based probes — protocols, ciphers, forward
  secrecy, preferences, vulnerabilities, client simulation, i.e. nearly
  the whole scan — never present the certificate, so an mTLS run's matrix
  would be near-identical to the plain one's.
- The ingress requests a certificate but does not require one
  (`fail_if_no_peer_cert: false`), so testssl completes its handshakes
  without one and reports `clientAuth: optional` / `clientAuth_CA_list:
  empty`. That pair **is** the 029 wire contract — no CA hints, so
  clients do not filter their certificates — and the plain scan observes
  it for free.
- What 029/030 actually built is authentication *semantics*: fingerprint
  pinning, refusal of unmatched certificates, `auth_match: :all` extras,
  the rpsr/1 preamble. A TLS scanner cannot see any of it.
  `test/integration/secure_ingress_*.exs` covers that, and tlsfuzzer is
  the tool for abusing the handshake itself.

### What testssl runs, and what it deliberately does not

The selection unit is the testssl **section**, not a case pattern —
testssl cannot run a subset of a section, and post-filtering would record
cases as "not run" that were in fact run, which is the thing `selection`
exists to prevent. `--cases`/`--exclude-cases` therefore take section
names: `protocols ciphers serverPreferences fs serverDefaults
headerResponse vulnerabilities browserSimulations cipherTests grease
rating singleCipher`.

Both defaults omit `cipherTests` (~370 ciphers × 2 protocols of
handshakes for an INFO table), `grease` and `rating`. Ask for them
explicitly when you want them.

testssl does not always honour that exactly: it emits a `rating` section
of its own accord on `testssl-reverse` (where the HTTP checks run) but
not on `testssl-ingress`. Those cases are reported as they arrive —
`observations.sections_requested` records what was asked for, and the
matrix records what came back.

`testssl-ingress` additionally omits `headerResponse` (`-h`). Every HTTP
probe testssl sends is `GET / Host: localhost:8888` — a forward-proxy
request naming the proxy itself. Unauthenticated it earns a 407;
authenticated it is refused by `SelfLoopGuard`. Grading those
headers would grade the proxy's own error page. On `testssl-reverse` the
section is meaningful, because a site actually forwards to the run's
upstream.

### `testssl-ingress` is the first suite that needs nothing

It creates no fixtures and makes **no JSON:API calls at all**: the proxy
port already speaks TLS (`provision_endpoint_cert: true` mints an
endpoint certificate at boot), so there is nothing to set up.
`TEST_API_KEY` and `TEST_TENANT_ID` are not required, and the shell
runner does not insist on a reachable dashboard for it.

`testssl-reverse` is the usual shape: it flips `reverse_proxy_enabled`
on, starts an in-process upstream, uploads a certificate, creates a site,
and unwinds all of it afterwards.

### Trust anchors: making the certificate checks mean something

Both endpoints serve throwaway certificates, so an out-of-the-box scan
reports a permanently failed chain of trust that says nothing at all.
Each suite hands testssl a trust anchor with `--add-ca`:

- **`testssl-reverse`** mints a **two-level** CA for the run. The site's
  uploaded `chain_pem` is the *intermediate*; the scanner trusts only the
  *root*. The leaf therefore does not verify on its own, and a green
  `cert_chain_of_trust` proves the listener actually served the
  intermediate it was given (`SiteCache` concatenates `chain_pem` onto
  the leaf). A one-level CA would prove nothing — the leaf would verify
  against the anchor whether or not a chain was served. Verified
  independently with `openssl s_client -showcerts`: the listener serves
  two certificates, leaf + intermediate.
- **`testssl-ingress`** uses the endpoint certificate itself, read off
  the listener during preflight. This is *tautological* — it only says
  the endpoint serves what it serves — but it removes a permanent
  CRITICAL that would otherwise dominate the matrix, while leaving the
  certificate checks that do carry information (key size, signature
  algorithm, lifetime, SAN match, revocation URIs) live. Two of those
  fail today.

  **This applies only while the endpoint certificate is self-signed.** With
  an operator-provided, CA-issued certificate (`SECURE_INGRESS_CERTFILE`)
  the runner passes no anchor at all: the chain is judged against
  testssl's root bundles like any public server's, the N8 waiver below is
  not applied, and `TESTSSL_SCAN_HOSTNAME` must name the certificate's
  hostname.

  **Since 2026-08-24 the tautology no longer even buys the green.**
  testssl verifies with its *bundled* OpenSSL 1.0.2, which refuses a
  certificate with `CA:FALSE` as a trust anchor (`error 20 at 0 depth:
  unable to get local issuer certificate`) — and the endpoint
  certificate is a self-signed leaf with `CA:FALSE`. OpenSSL 3 on the
  same two files says `OK`, and the anchor the runner writes is
  byte-identical to what `:8888` serves, so the resulting
  `cert_chain_of_trust — CRITICAL: failed (chain incomplete)` is
  **waived** ([N8](CONFORMANCE_FINDINGS.md#n8), ingress suite only). It
  was green in the 2026-08-22 baseline; no
  report from that day survives and `:3.2` is a moving image tag, so an
  image rebuild that swapped the bundled OpenSSL is the likely, unproven,
  explanation. The reverse suite is unaffected: its anchor is a real
  `CA:TRUE` root.

### Reading a testssl run

Every finding is one case, id `<section>/<testssl id>`. Severity maps to
status, and **`LOW` is a failure**:

| testssl severity | case status |
|---|---|
| `OK`, `INFO` | pass |
| `LOW`, `MEDIUM`, `HIGH`, `CRITICAL` | **fail** |
| `WARN` | skip ("check couldn't be performed") |
| `DEBUG` | dropped, not shown |

The line sits at `LOW` on purpose: the TLS-configuration findings this
suite exists to catch — CBC suites, missing server cipher order, obsolete
cipher lists, ticket-key rotation, LUCKY13 — are nearly all `LOW`.
Drawing it at `MEDIUM` would hide exactly the signal.

`INFO` carries most of the interesting *content* but passes, so a changed
INFO value never moves the diff on its own. The report's `observations`
therefore lift the values worth comparing by eye into `highlights` (ALPN,
cipher order, curves, signature algorithms, client auth, session
resumption, certificate facts, grade).

**Attribution.** A finding that is red for a reason other than the
listener's configuration is labelled in its detail and listed under
`observations.attributed`:

- `[fixture]` — the run's own certificate or upstream is what it is and
  always will be (a locally minted certificate has no CRL or OCSP URI;
  the run's upstream sends no HSTS and compresses its responses).
- `[scanner]` — testssl is wrong. **No finding carries this label today**,
  and `FS_KEMs`'s history is why the bar is high: it wore the label from
  2026-08-22 while the finding was **real**, because the disproof had been
  measured on the host BEAM instead of the container's
  ([F28](CONFORMANCE_FINDINGS.md#f28)). Once that was fixed the label
  became true, and the case then became a **waiver**
  ([N10](CONFORMANCE_FINDINGS.md#n10)) — which is what a red that can never
  go away calls for. Before labelling anything `[scanner]`, reproduce the
  claim inside the process the scanner is actually scanning.

Labelled findings still **fail**. Reclassifying them as passes would hide
the day one of them changes, which is the only interesting thing they can
do.

**Two things testssl reports are deliberately not cases.** The raw
server certificate (`cert`, whose finding text is the PEM body) is data,
not a check — `cert_fingerprintSHA256` identifies the certificate in one
stable line instead. And `clientProblem*`:

**`clientProblem*` is not a case.** testssl's top-level `clientProblemN`
entries describe the machine running the scan (`engine_problem`: "No
engine or GOST support via engine with your /usr/bin/openssl"), not the
target. They are recorded in `observations.client_problems` and kept out
of the matrix.

**Run validity.** A dropped probe does not look like an error to testssl,
it looks like a finding — "TLS 1.2: not offered" — and the diff would
faithfully report it as a regression. Every run that includes the
`protocols` section is therefore checked against controls (both listeners
offer TLS 1.3 and TLS 1.2 and nothing below); a run whose controls
disagree with reality is reported as an **error** rather than recorded as
a matrix. Re-run it. (A run narrowed to sections that exclude `protocols`
has no controls to check and is not second-guessed.)

**Truncation.** testssl appends findings to its JSON file as it produces
them and only writes the closing brackets at the end, so a killed or
timed-out scan leaves real findings behind an invalid ending. The parser
repairs the document, keeps what was reached, and sets
`observations.truncated: true`.

## Running

### From the Observatory

Observatory → **Conformance** tab → *Run Conformance* → tick the suites
(every suite this box can run starts ticked; *All* / *None* as on the load
picker; a suite whose prerequisite is missing is greyed out with the
reason) → *Run N Suites*. The suites run **one after another** — they all
dial the same listeners — each as its own run row, so a batch of three
produces three rows with three diffs. Each run streams its output live;
when it completes the row shows `passed/executed` plus the diff badge, and
expanding it shows the case matrix. Schedules (Configuration tab) accept
`Conformance` as a test type with the same suite checkboxes, stored as
`options["suites"]` (older rows with a single `options["suite"]` still
run).

A batch is a single trigger: the PullWorker creates the first suite's run
and the TestWorker creates each later run right before it starts (not up
front as pending — `StuckRunCleanupWorker` fails anything pending for more
than five minutes, and the earlier suites take longer). Follow-on rows share
the batch's trigger, target, schedule and git attribution and carry the
full list in `config["suites"]`.

#### A regular h2spec lane

The two h2spec suites are the ones that notice a change to how bodies move
through the HTTP/2 codec (paced writes, the held and streamed body paths
of spec 046), and until spec 047 they only ever ran by hand. Keep them on a
schedule: Configuration tab → *New schedule* → name `h2spec lane`, test
type **Conformance**, tick `h2spec-reverse` and `h2spec-forward`, cron
`0 3 * * *` (nightly) against the local target. `h2spec-forward` needs
Docker and its `/etc/hosts` line (see its preflight); on a box without
them tick `h2spec-reverse` alone. Run the lane by hand as well after a
change to the body path, rather than waiting for the night: compare the
run's diff against the baselines below, where a red case that was green
is new.

MCP: `list_conformance_suites` (each suite reports whether this deployment
can run it, and why not when it cannot), `run_conformance_tests` (`suite`,
optional `sections` and `exclude_cases`), then
`list_test_runs type=conformance` / `get_test_run`.

### From the shell

```bash
TEST_TENANT_ID=<system-test-tenant-uuid> ./conformance/run_conformance.sh h2spec-reverse
```

A subset, for iterating on one family:

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh autobahn-server --cases "7.*"
```

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh autobahn-client --exclude-cases "9.* 12.* 13.*"
```

The garden needs a one-time preparation on each machine — it builds three
reference proxies from source, which is tens of minutes and several GB, and
must never happen inside a timed run:

```bash
./conformance/http_garden_prepare.sh
```

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh http-garden-reverse
```

Its case patterns are group names, ids or globs rather than spec sections:

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh http-garden-reverse --cases "trophy ours/*chunk*"
```

⚠️ **The garden's `a` is test data, not a name anyone chose for brevity.**
It cannot be renamed to something more descriptive. `Host: a` is authored
into the corpus **as bytes**, and seven payloads carry a
`Content-Length` counting a body that contains it — `Content-Length: 31`
is exactly the length of `GET /evil HTTP/1.1\r\nHost: a\r\n\r\n`.
A longer name silently invalidates those smuggling vectors, which is the
one thing a conformance corpus must never do. Give the `/etc/hosts` line
a comment instead:

```
172.31.244.10 a   # HTTP Garden conformance corpus — authored into the payload bytes, do not rename
```

(`http11probe` has the opposite property and is freely renameable: it
computes every such length at run time.)

The forward suite needs, on the proxy host, in addition to the garden images:
the relay's source address bound to a proxy user in `TEST_TENANT_ID`
(`mix run system_test/setup_tenants.exs` binds `127.0.0.3` to the System
Test tenant; macOS also needs `sudo ifconfig lo0 alias 127.0.0.3 up`),
`172.31.244.10 a` in `/etc/hosts`, and `a@both` on the SSRF allowlist
(`ssrf_connect_allowlist` in `config/dev.exs`, or `SSRF_CONNECT_ALLOWLIST`
when starting the server). The suite sends one
real request through the relay before starting any reference container and
names whichever prerequisite is missing — a `407` here costs one
`AuthRateLimiter` failure, not fifty-three.

**The host's port 80 is NOT a prerequisite** — and that is deliberate.
The corpus says `Host: a` with no port, so the proxy dials `a:80` and the
port cannot move; what moves is the address in front of it. The echo runs
on a bridge of its own (`conformance-garden-echo-net`, created by the
runner on first use) at `172.31.244.10`, owning port 80 in its own
namespace, and publishes nothing. A host that serves port 80 — this one
runs caddy — therefore runs the suite fine. `@forward_echo_ip` in
`http_garden_runner.ex` and the `/etc/hosts` line must agree; changing one
means changing the other.

⚠️ **A containerised proxy copies the host's `/etc/hosts` at container
creation**, so editing the host file is not enough — recreate the app
container (`docker compose up -d --force-recreate app`) and confirm with
`docker exec alternera_proxy_app getent hosts a`. Do not reach for
`extra_hosts:` in `docker-compose.yml` to avoid the recreate: setting that
key makes docker generate the container's hosts file instead of copying
the host's, which drops the machine's own hostname and every other
conformance origin along with it.

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh http-garden-forward
```

The probe suites need their own one-time preparation — it clones the
pinned checkout, builds the .NET CLI into an image (~2 minutes, ~330 MB)
and snapshots the published comparison grid:

```bash
./conformance/http11probe_prepare.sh
```

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh http11probe-reverse
```

Its selection is either **one category** or a list of **exact test ids**;
the probe has no globs and no exclude flag of its own, so exclusions are
applied to the report afterwards (and recorded in `selection`, which is
what keeps the run-to-run diff comparing like with like):

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh http11probe-reverse --cases "Smuggling"
```

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh http11probe-reverse --cases "SMUG-CHUNK-NEGATIVE COMP-BASELINE"
```

The forward variant needs three things on the **proxy host** that the
reverse one does not, because the probe's `Host` is the address it dialled
and a forward proxy *dials `Host`* — so the two ends have to resolve the
same name to different addresses (§ "Why the probe's forward door is a
different topology"):

```bash
sudo sh -c 'echo "127.0.0.5 http11probe   # Http11Probe conformance origin" >> /etc/hosts'
```

```bash
sudo ifconfig lo0 alias 127.0.0.5 up   # macOS; the relay's 127.0.0.3 too
```

…and `http11probe` on the SSRF allowlist at both doors (an entry without
`@both` answers for a reverse site's upstream alone), which the running
server reads at boot:

```bash
SSRF_CONNECT_ALLOWLIST=localhost@both,127.0.0.1@both,http11probe@both PRO=True mix phx.server
```

The name is deliberately suffix-less. `.local` is reserved for multicast
DNS (RFC 6762) and `.test` for testing (RFC 6761) — both carry resolver
behaviour that can answer before `/etc/hosts` does — while a bare label
is answered from the hosts file with no special casing. The HTTP Garden's
`a` is a bare label for the same reason.

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh http11probe-forward
```

`h2spec-forward` reuses that same `/etc/hosts` line, the same allowlist
entry and the same `127.0.0.3` source, one port up:

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh h2spec-forward
```

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh h2spec-forward --cases "http2/6.5 hpack"
```

### Check every prerequisite at once

```bash
./conformance/run_conformance.sh --doctor
```

One pass over everything a suite can need — docker CLI and daemon, the
compose plugin, bind-mount translation when running in a container, the
prepared images (with the tags actually pinned in the runner modules), the
live listeners, and the forward suites' `/etc/hosts` names and loopback
aliases — printing the fix for each and exiting non-zero if anything
blocks. Worth running before the first suite on a new machine.

It exists because these are otherwise found **one failed run at a time**,
and several fail with a message that names something other than the cause:
a missing CLI reads as "needs docker" on a host that has docker; an
untranslated bind mount reads as "no usable JUnit report" *after* every
case has run; an SSRF refusal reads as a stream reset. The doctor also
states plainly what it *cannot* check from outside the server — the SSRF
allowlist and `TEST_TENANT_ID` — rather than implying those are fine.

It never prepares anything: the two prepare steps stay separate and
deliberate (see below), so a run can never silently start a tens-of-minutes
build that the Observatory's port timeout then kills halfway.

The docker prerequisites are also checked as a fast gate before any
docker-only suite, so a misconfiguration fails in seconds with the real
cause instead of minutes in.

### On macOS with Colima

Colima works in place of Docker Desktop for every suite but
`http-garden-forward`, with no change to the runners. Measured
2026-10-22 on Colima 0.10.3 (`vz` VM, Docker Engine 29.5.2):

| Suite | Result |
|---|---|
| `http11probe-reverse` | 159 passed, 0 failed, 54 skipped |
| `http11probe-forward` | 158 passed, 0 failed, 55 skipped |
| `http-garden-reverse` | 51 passed, 0 failed, 2 skipped |
| `http-garden-forward` | does not run on macOS (below) |

**The daemon.** `colima start` makes `colima` the current docker
context. After `colima stop` the CLI falls back to the `default` context,
whose `/var/run/docker.sock` does not exist on a Colima-only Mac, and the
doctor reports "docker CLI present but the daemon is not reachable".
Start Colima again rather than creating the socket by hand.

**`host.docker.internal`.** Colima resolves it in every container to
`192.168.5.2`, Lima's address for the host, as Docker Desktop resolves it
to its own gateway. The runners pass `--add-host` only on Linux, so on
macOS they rely on this, and it holds: a container reaches the proxy's
`8888`, `8080`, `8443` and the dashboard's `4000` through that name.

**The prepare steps** run unchanged and build into the VM's disk: about
330 MB for http11probe and about 9 GB for the garden (`http-garden-soil`
1.9 GB, `http-garden-haproxy` 2.7 GB, `http-garden-nginx_proxy` 2.3 GB,
`http-garden-pound` 2.0 GB). Give the VM disk room for them.

**`http-garden-forward` does not run on macOS**, under Colima or Docker
Desktop. Its echo sits on a bridge network of its own at `172.31.244.10`
(F30) and the proxy, a host process, has to dial it there; macOS has no
route into the VM's bridge networks, so the dial times out. Before
`3c6bd6280` (2026-08-29) the echo published the host's port 80 and `a`
pointed at `127.0.0.1`, which is why an older Mac setup carries
`127.0.0.1 a` in `/etc/hosts`: that line no longer matches what the
runner does. Going back to it on a Mac needs root for port 80, since
macOS refuses an unprivileged bind to `127.0.0.1:80`; Docker Desktop's
privileged helper made that bind, Colima forwards ports as the user and
cannot. Run the forward garden on a Linux host.

### From the dev container (Docker-outside-of-Docker)

When the app itself runs in `alternera_proxy_app` (`docker-compose.yml`,
host networking), every docker-only suite spawns its tool as a **sibling**
container through the host's daemon. That needs five things, all of which
were missing on 2026-08-24 and each of which fails with a message that
names something else:

Run `--doctor` (above) first — it reports all of these in one pass. The
list below is what each one means and why its own error message points
somewhere else.

1. **A `docker` CLI new enough for the host daemon**, plus the **compose
   plugin** (`http-garden-*` shells out to `docker compose`, and
   `docker-ce-cli` does *not* include it), the socket, and the
   group. `Dockerfile.dev` installs `docker-ce-cli docker-compose-plugin`
   from Docker's apt repo —
   Debian bookworm's `docker.io` is API 1.41 and the daemon refuses
   anything below 1.44 ("client version 1.41 is too old") — bind-mounts
   `/var/run/docker.sock`, and gives `deploy` a `docker` group whose GID
   matches the host's (`DOCKER_GID` build arg, default 989; `getent group
   docker` on the host). Without the CLI the suite says *needs docker on
   the machine running the suite*.
2. **`HOST_PROJECT_DIR`** (compose sets it to `${PWD}`). A `docker run -v
   /app/conformance/reports:/reports` from inside the container is
   resolved by the **host** daemon against the **host** filesystem, where
   `/app` does not exist — so h2spec ran all 147 cases and its JUnit
   landed in an empty directory ("no usable JUnit report"). Every runner
   passes its `-v` sources through `Conformance.docker_mount_path/1`,
   which rewrites `/app` to that path; unset, paths pass through
   unchanged (bare-metal, CI).
3. **`python3` in the image** for the address checks. `check_address` binds
   a socket with python3, falling back to `ip addr` / `ifconfig`
   (assignment) and then `ping` (routing only, and 127/8 routes whether or
   not the alias exists). *Fixed 2026-08-24:* with none of them available it
   used to run a command that did not exist and report **"127.0.0.5 cannot
   be bound on this machine"** about an address that was up — sending the
   reader after a loopback alias instead of after the missing tool. It now
   returns a distinct "could not determine", warns, and lets the run
   proceed. Absence of a way to check is not a failed check.
4. **`ALTERNERA_REVERSE_PROXY_ENABLED=true`** in `.env` — a boot-time flag, off by
   default, and the reverse suites' target (`:8443` *not reachable*).
5. **`SSRF_CONNECT_ALLOWLIST=localhost@both,127.0.0.1@both,http11probe@both,a@both`** in
   `.env` (the container reads `.env`, not a shell export). Without
   `http11probe@both` the h2spec-forward preflight fails as *the proxy reset the
   stream (0x2)*, and the only place that says why is the proxy log:
   `{:ssrf_blocked, :loopback_address}`. `a` is the HTTP Garden's.

Each `.env` change needs `docker compose up -d app`; the Dockerfile
changes need `docker compose build app` first. Check for a running
`alternera-*` sibling container before restarting — a restart kills the run in
flight.

Two checks stand between a typo and a wasted run. `run_conformance.sh`
verifies, before it starts anything, that the name **resolves here**, that
it resolves to the **origin** rather than the relay (pointing it at the
relay makes the proxy dial itself), and that the address can actually be
**bound** — the real prerequisite behind "is the loopback alias up",
and what fails a minute into a run when it is not. Then one real request
goes through the whole chain before the other 212, and names whichever
prerequisite is still missing — distinguishing "the name does not
resolve" from "it resolves fine and the SSRF allowlist is the block". `HTTP11PROBE_TARGET_NAME`
changes the name if `http11probe` is awkward — it is also the
reverse suite's site hostname, and those are unique across all tenants.
Any name works: every probe payload that embeds the host inside a
smuggled request computes its `Content-Length` at run time, so no case
depends on how long the name is.

Why no pipeline with a `rewrite_host` transformation to reach the echo: a
transforming pipeline makes the forwarder rebuild the request head from its
parsed view, which erases exactly the lenient-parse findings this door exists to measure
([HTTP_GARDEN_FORWARD_PLAN.md](HTTP_GARDEN_FORWARD_PLAN.md) §3).

If a reference will not build on your platform, drop it — the verdict works
with two:

```bash
HTTP_GARDEN_REFS=haproxy,nginx_proxy ./conformance/http_garden_prepare.sh
```

The ingress TLS scan needs no tenant and no dashboard at all:

```bash
./conformance/run_conformance.sh testssl-ingress
```

```bash
TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh testssl-reverse --cases "protocols vulnerabilities"
```

Environment (same contract as the system-test runner):

| Variable | Default | Meaning |
|---|---|---|
| `PROXY_HOST` / `PROXY_PORT` | `127.0.0.1` / `8888` | proxy (reachability check only) |
| `PHOENIX_HOST` / `PHOENIX_PORT` / `API_BASE_URL` | `127.0.0.1` / `4000` | dashboard JSON:API |
| `TEST_API_KEY` | contents of `.system_test_api_key` | system-test API key |
| `TEST_TENANT_ID` | — (required) | tenant the fixtures are created in |
| `CONFORMANCE_REVERSE_TLS_PORT` | `8443` | reverse TLS listener (h2spec) |
| `CONFORMANCE_REVERSE_HTTP_PORT` | `8080` | plain reverse listener (Autobahn) |
| `CONFORMANCE_CASES` | — | case patterns, same as `--cases` |
| `CONFORMANCE_EXCLUDE_CASES` | — | case patterns to skip, same as `--exclude-cases` |
| `H2SPEC` | — | explicit h2spec binary |
| `H2SPEC_SECTIONS` | — | subset, e.g. `"http2/6.5 hpack"` (alias of `CONFORMANCE_CASES`) |
| `H2SPEC_CASE_TIMEOUT` | `3` | per-case seconds (cases that expect silence cost a full timeout) |
| `AUTOBAHN_IMAGE` | pinned tag | override when the pinned image tag is withdrawn |
| `AUTOBAHN_TIMEOUT_MS` | 45 min | hard cap; the container is killed, not just detached |
| `CONFORMANCE_FUZZINGSERVER_PORT` | `9001` | loopback port `autobahn-client` publishes |
| `TESTSSL` | — | explicit `testssl.sh` path (else PATH, else docker) |
| `TESTSSL_IMAGE` | pinned `ghcr.io/testssl/testssl.sh:3.2` | override when the pinned tag is withdrawn |
| `TESTSSL_TIMEOUT_MS` | 20 min | hard cap; the container is killed, and the partial report is still read |
| `TESTSSL_SCAN_HOSTNAME` | `localhost` | the name the scan uses for SNI and certificate name checks (the address always comes from `--ip`). Set it to the certificate's name when the ingress serves an operator-provided certificate, or `cert_trust` is red for the runner's choice |
| `HTTP_GARDEN_RELAY_PORT` | `18888` | `http-garden-forward`: port the driver container reaches the relay on |
| `HTTP_GARDEN_RELAY_BIND` | `127.0.0.1` (macOS) / `0.0.0.0` (Linux) | relay bind address; Linux containers arrive on the docker bridge |
| `HTTP_GARDEN_SOURCE_IP` | `127.0.0.3` | address the relay dials the proxy from — must be IP-bound to a proxy user in `TEST_TENANT_ID` |

Artifacts land in `conformance/reports/conformance_<suite>_<ts>.*`: the
JSON report the Observatory worker consumes, the raw console log, and for
h2spec its JUnit XML. Autobahn additionally keeps the whole `wstest`
output tree (`conformance/reports/<suite>_<ts>/`) — the per-case JSON
reports there carry wirelogs, which is where you go when a single case
needs to be understood byte by byte. The report contract is documented in
`AlterneraProxy.Conformance`.

A full h2spec run is ~147 cases and takes about 2–3 minutes; most of that
is the per-case timeout on cases where the correct behavior is to send
nothing. A full Autobahn run is ~500 cases; the framing and compression
families are quick, the 9.\* limits family moves 16 MiB messages through
the relay and dominates the wall clock. Both runners cap themselves
(`AUTOBAHN_TIMEOUT_MS`, 45 minutes by default) and kill the container
rather than leaving it detached.

## Reading results

Case ids are the suite's own numbering, so a row in the UI can be matched
to a line in the raw log.

- h2spec: `<spec>/<section>/<n>` — `http2/5.1/2` is RFC 7540 §5.1, case 2
  **as numbered on h2spec's console** (`× 2: idle: Sends a RST_STREAM
  frame`). The detail column is `expected <frames> | got <frame or
  Timeout>`.
- Autobahn: the case id verbatim (`9.1.1`), grouped by section (`9.1`),
  with the case's own prose description as the title. The detail column is
  `behavior <B> | close <C> | remote code <N>`, and is blank for a clean
  `OK`/`OK` case.

Autobahn scores each case twice, and both scores must be good for the row
to pass: `behavior` in `OK`/`NON-STRICT`/`INFORMATIONAL` **and**
`behaviorClose` in `OK`/`INFORMATIONAL`. A `WRONG CODE`, `UNCLEAN` or
`FAILED BY CLIENT` close therefore fails the case — for a proxy that is
the interesting half. `UNIMPLEMENTED` is recorded as a **skip**, not a
failure: it means the peer never negotiated the feature the case needs.

An Autobahn report also carries an `observations` block: tallies of both
scores, and `compression_negotiated`, which is `false` when every
compression case came back `UNIMPLEMENTED` (the handshake lost
`Sec-WebSocket-Extensions` somewhere) and `null` when the run contained no
compression cases at all.

The diff compares against the previous completed run of the **same suite,
on the same target** (by target-snapshot name), **with the same case
selection**: `new_failures` are cases that failed now but not then;
`fixed` the reverse. A `--cases "7.*"` run is only diffed against previous
`--cases "7.*"` runs — otherwise every case it never ran would be reported
as "fixed" — and a subset run in the middle of the history does not break
the chain for the full runs around it. The first run of a given selection
has no diff.

## Waived cases

A handful of cases are **waived**: the suite still runs them and still reports
them, but they are recorded as a `skip` carrying the reason instead of counting
as failures. The register is
[`AlterneraProxy.Conformance.Waivers`](../lib/alternera_proxy/conformance/waivers.ex)
— one module, read by the runners, and the only place a waiver can come from.
It holds the full text for each; the reasons are deliberately not duplicated
here, because two copies drift and the one inside the report is the one a
reader meets.

Waiving does **not** drop the case. The suite keeps its full case count, so its
totals stay comparable with the other door's and with every baseline below —
a waived case shows up in the `skipped` column, which is why `h2spec-forward`
reads `144 / 0 / 3` where the reverse door reads `145 / 0 / 2`.

Today, nine cases — thirteen entries across eight suites, since a case
waived at two doors is two entries:

| suite | case | in short |
|---|---|---|
| `autobahn-server` only | `6.1.2` | A zero-byte non-final continuation frame is refused with close 1008 by the Bandit echo fixture behind the relay, which forwarded every byte ([N9](CONFORMANCE_FINDINGS.md#n9)). `autobahn-client` has no Bandit in its path and is not waived. |
| `testssl-ingress` only | `serverDefaults/cert_chain_of_trust` | The anchor is the endpoint's own `CA:FALSE` leaf, and testssl's bundled OpenSSL 1.0.2 refuses a non-CA anchor; OpenSSL 3 accepts the same files ([N8](CONFORMANCE_FINDINGS.md#n8)). The reverse suite trusts a real root and is **not** waived. |
| `testssl-ingress`, `testssl-reverse` | `fs/FS_KEMs` | We offer and prefer `X25519MLKEM768`, but testssl only sends an ML-KEM key share when that group is first in `supported_groups`, and we answer a classical key share instead of forcing a HelloRetryRequest ([N10](CONFORMANCE_FINDINGS.md#n10)). Green would cost a round trip on every handshake. |
| `testssl-reverse` only | `serverDefaults/cert_revocation` | The certificate graded is the suite's own, minted per run from a throwaway CA, so it can never carry CRL or OCSP URIs ([N11](CONFORMANCE_FINDINGS.md#n11)). Still scored on `testssl-ingress`, where the certificate is the operator's. |
| `h2spec-reverse`, `h2spec-forward` | `http2/5.1.2/1` | We advertise `SETTINGS_MAX_CONCURRENT_STREAMS` and limit concurrency with the per-tenant `StreamBudget` instead of enforcing it per connection ([N5](CONFORMANCE_FINDINGS.md#n5)). **A decision, expected to be revisited** — the module says what stays open and what would reopen it. |
| `h2spec-forward` only | `http2/3.5/2` | Over plain h2c the preface IS the protocol detection, so an invalid one is indistinguishable from a malformed HTTP/1.1 request and gets the `400` that [F10](CONFORMANCE_FINDINGS.md#f10) asked for ([N7](CONFORMANCE_FINDINGS.md#n7)). The reverse listener has ALPN and genuinely passes, so it is **not** waived there. |
| `http11probe-forward` only | `compliance/COMP-METHOD-CONNECT` | `CONNECT` is the forward port's purpose, so `200 Connection established` is the right answer to a case written for a server that does not tunnel ([N4](CONFORMANCE_FINDINGS.md#n4)). The reverse listener answers 405 and genuinely passes. |
| `http-garden-reverse`, `http-garden-forward` | `ours/trailing-space-chunk-size` | We refuse `5 \r\n` where the references normalise, re-frame or forward it; green here is only reachable by failing the normative `SMUG-CHUNK-SIZE-TRAILING-OWS` ([N6](CONFORMANCE_FINDINGS.md#n6)). A permanent fact. |
| `http-garden-reverse`, `http-garden-forward` | `trophy/16-bare-lf-head` | We answer a bare-LF head with a fast `400` where the references normalise it to CRLF; RFC 9112 only permits acceptance ([N1](CONFORMANCE_FINDINGS.md#n1)). **A decision** — a real client that works through nginx and breaks against us reopens it. |

**Not every deliberate red is waived** — the testssl `cert_extlifeSpan`
finding stays failing on purpose, because it is a behaviour we might still
change and a red line is the cheapest reminder. The module's moduledoc
carries the bar a waiver has to clear and lists that exclusion, so that file
is the whole picture rather than half of it. Read it before adding one.

## Triaging an Autobahn run: look past the case matrix

`WebSocketRelay` forwards bytes untouched, so a green matrix does **not**
mean the run found nothing. The component that actually parses the fuzzed
frames is the passive `WebSocketFrameRecorder`, and its contract is to
fail without affecting forwarding — every failure is a silent recording
gap, stamped on the session and invisible to the suite.

After a run, ask the database what recording did:

```sql
SELECT recording_stopped_reason, count(*)
FROM websocket_sessions
WHERE inserted_at > now() - interval '30 minutes'
  AND recording_stopped_reason IS NOT NULL
GROUP BY 1 ORDER BY 2 DESC;
```

This is how the permessage-deflate blackout was found and then confirmed
fixed. The report's `observations` block covers what is visible from
outside:
`compression_negotiated: false` means every compression case came back
`UNIMPLEMENTED`, which for a verbatim relay means the 101 handshake lost
`Sec-WebSocket-Extensions` — a genuine forwarding bug wearing a row of
skips.

Also expect a run to leave ~500 `websocket_sessions` and tens of thousands
of `websocket_messages` rows in the System Test tenant. Retention handles
them, but the monitor's WebSocket tab is noisy for a while afterwards.

## Autobahn baseline (2026-08-22)

Both roles, full suite, ~20 minutes each on an M-series Mac (the image is
amd64 and runs under emulation):

| Suite | Cases | Passed | Failed | Skipped |
|---|---|---|---|---|
| `autobahn-server` | 517 | 516 | 1 | 0 |
| `autobahn-client` | 517 | 517 | 0 | 0 |

The suite's first run paid for itself: it found a total recording blackout
on compressed WebSocket sessions that nothing else could see (below).

`autobahn-client` is clean: 514 `OK` and 3 `INFORMATIONAL` on both the case
and the close score, with all 216 compression cases executed. The leg
`Streaming.WebSocketUpgrade` dials and the upstream half of the relay hold
up against the whole suite.

`autobahn-server`:

Zero skips is the headline: all **216** compression cases (12.\*, 13.\*)
executed, so `Sec-WebSocket-Extensions` survives the 101 handshake in both
directions and permessage-deflate is negotiated end to end through the
relay. Behaviour tallies were 509 `OK`, 4 `NON-STRICT`, 3 `INFORMATIONAL`,
1 `FAILED`; closing behaviour 513 `OK`, 3 `INFORMATIONAL`, 1 `FAILED` — no
`UNCLEAN` and no `WRONG CODE`, so the relay's half-close and drain are
behaving.

### The one red case is the fixture, not the proxy — and is now waived

`6.1.2` — *"Send fragmented text message, 3 fragments each of length 0"* —
came back `behavior FAILED | close FAILED | remote code 1008`. The middle
frame is a zero-byte non-final continuation, and **Bandit** answers that
with `1008 "Received zero byte non-fin continuation frame"`
(`bandit/lib/bandit/websocket/connection.ex`). The proxy relayed the
frames faithfully; our echo upstream chose to close. Since 2026-08-24 it is
**waived** in `Conformance.Waivers` (finding N9 in
`docs/CONFORMANCE_FINDINGS.md`): the case still runs and is still in the
report, as a skip carrying that reason, so `autobahn-server` reads
**516 / 0 / 1**. It is not a proxy finding, and it is a reminder that "the
reference peer is green" is an assumption worth checking per case — the
waiver reopens if the fixture moves off Bandit.

### The real finding was invisible in the matrix — and is now FIXED

Every one of the 216 compression cases lost recording, on **both** roles:

```
pmd_inflate_error:client_to_server | 154
pmd_inflate_error:server_to_client |  62
                                     ---
                                     216
```

The cause was **not** the negotiated RFC 7692 parameters, which was the
first and obvious-looking theory. It was process ownership:

```
{:error, :not_on_controlling_process}
```

A zlib stream belongs to the process that called `:zlib.open/0`.
`WebSocketFrameRecorder.new/3` opened the inflate context eagerly, in the
CONNECTION process where `Streaming.WebSocketUpgrade` builds the
recorders — but `Streaming.WebSocketRelay` then spawns a process per
direction and feeds them from there. So the first compressed frame of
every session failed, both directions, whatever the parameters said.
Forwarding was unaffected (the relay is verbatim), which is exactly why
all 216 cases were green while **no permessage-deflate WebSocket traffic
was recorded at all**.

The context is now opened lazily on the first compressed message, in the
process that feeds it. Verified live on the same 18 cases: 18/18 sessions
stopped before, 18/18 recorded after.

Two things this cost, worth remembering:

- Every unit test built and fed the recorder in one process, so none of
  them could see it. The regression tests now build in one process and
  feed from another, matching the relay's actual shape.
- `inflate_chunk/3` caught the failure as a bare `:error` and discarded
  the reason, so the logs said "PMD inflate failed" and nothing more. It
  now carries the reason, which is what identified the bug in one run.

The parameter theory is worth explicitly retiring: a receiver that keeps
its context still decodes a `no_context_takeover` sender correctly
(nothing back-references the old window), and inflating with window 15
handles any sender window ≤ 15. Neither parameter needs honouring for
correct decoding.

## h2spec-reverse baseline (2026-08-24, H2HolderCodec inbound path)

147 cases: **145 pass, 0 fail, 2 skip** — the suite **passes**. The two
skips are h2spec's own constant (`http2/6.9.2/2`) and one waived case
(`http2/5.1.2/1`, [N5](CONFORMANCE_FINDINGS.md#n5) — see "Waived cases"
above).

**Closed the whole H2 codec group on 2026-08-24**, 110 → 145 in six
measured steps, 0 new failures at any of them
(the per-step diff lines were recorded in the H2 codec plan, since
deleted; the fixes are F15 and F19–F23 in
[CONFORMANCE_FINDINGS.md](CONFORMANCE_FINDINGS.md)):

| step | fixed | after |
|---|---|---|
| F19 send-window clamp | `generic/2/{2,3}`, `http2/6.5.3/1`, `6.9.1/1`, `6.9.2/1` | 115 / 31 |
| F20 + F21 PRIORITY and the interleave check | `http2/4.3/2`, `5.3.1/{1,2}`, `5.5/2`, `6.2/1`, `6.3/{1,2}` | 122 / 24 |
| F22 request validation | `http2/8.1/1`, `8.1.2/1`, `8.1.2.1/{1,2,3,4}`, `8.1.2.2/{1,2}`, `8.1.2.3/3` | 131 / 15 |
| F23 idle streams | `http2/5.1/{1,2,3}`, `5.1.1/{1,2}`, `6.4/2` + `5.1/{9,12}` | 139 / 7 |
| F23 half-closed and closed | `http2/5.1/{5,6,8,11}`, `6.1/2`, `6.9/2` | 145 / 1 |
| N5 waived | `http2/5.1.2/1` → skip | **145 / 0 / 2** |

The historical 36-red breakdown is kept below, because the groups are the
map of what the codec did not enforce and every one of them is now a
regression risk rather than a to-do:

- **§8.1.x request validation (9):** unknown or response pseudo-headers, a
  pseudo-header in trailers or after a regular field, `connection`, a bad
  `te`, uppercase header names (served 200), a missing `:scheme` — the gaps
  in `HeaderTranslator.validate_request_pseudo/1`
  ([F22](CONFORMANCE_FINDINGS.md#f22)). The direct H2→H2 path runs no
  validator at all.
- **§5.1 stream-state machine (14):** frames on idle / half-closed /
  closed streams are ignored rather than answered with
  `STREAM_CLOSED`/`PROTOCOL_ERROR`; even and non-increasing stream ids are
  served ([F23](CONFORMANCE_FINDINGS.md#f23)).
- **Flow control (5):** the send window is all-or-nothing, so a window
  smaller than the next chunk sends nothing — DATA past a 1-byte window, a
  shrunk `SETTINGS_INITIAL_WINDOW_SIZE`, an overflowing `WINDOW_UPDATE`
  ([F19](CONFORMANCE_FINDINGS.md#f19)), and `generic/2/2-3`, where the
  response body never arrives after a `WINDOW_UPDATE` or `PRIORITY` on a
  half-closed(remote) stream.
- **PRIORITY (4):** discarded before any validation — stream 0, wrong
  length, self-dependency ([F20](CONFORMANCE_FINDINGS.md#f20)).
- **CONTINUATION interleave (3):** frame types the parser skips bypass the
  check ([F21](CONFORMANCE_FINDINGS.md#f21)).
- **`MAX_CONCURRENT_STREAMS` (1):** advertised but not enforced per
  connection — a deliberate revert
  ([N5](CONFORMANCE_FINDINGS.md#n5)), not a defect. **Waived 2026-08-24**
  after the decision was re-taken; the register says what stays open.

**Moved from 45 red to 36 on 2026-08-23** (run `75f642e0`, diffed against
the previous full run: 9 fixed, 0 new). The nine are
`http2/8.1.2.3/{1,2,4,5,6,7}` and `http2/8.1.2.6/{1,2}` — a malformed
request now refused with `RST_STREAM(PROTOCOL_ERROR)` rather than
`INTERNAL_ERROR` ([F16](CONFORMANCE_FINDINGS.md#f16)) — plus `generic/5/1`,
an indexed HPACK header block with an empty value that used to crash the
bridge translator ([F17](CONFORMANCE_FINDINGS.md#f17)). The three
`hpack/5.2` cases passed before and after, but they now pass honestly:
malformed Huffman answers `GOAWAY(COMPRESSION_ERROR)` instead of raising
inside HPAX and closing the connection with no GOAWAY at all
([F18](CONFORMANCE_FINDINGS.md#f18)) — which the suite scored as a pass
either way.

## h2spec-forward baseline (2026-08-24, the peek loop in front of the codec)

147 cases: **144 pass, 0 fail, 3 skip** — the suite **passes**, and
**`differing` is 0**: the forward door and the reverse listener now answer
all 147 the same way. The three skips are h2spec's constant
(`http2/6.9.2/2`) and the two waived cases (`http2/5.1.2/1` at both doors,
`http2/3.5/2` here only — see "Waived cases" above).

**Closed alongside the reverse door on 2026-08-24**, 106 → 144, 0 new
failures at any step. The codec fixes moved both doors identically; two
things were forward-only:

- **The GOAWAY code map** (candidate #21). `refuse_connection/3` coded
  every peek-stage refusal `HTTP_1_1_REQUIRED` except invalid SETTINGS, so
  the F20/F21 router fixes would have turned forward-door timeouts into
  wrong-code GOAWAYs and stayed red. `{:frame_parse, :frame_size_error}` →
  `0x6`, every other `{:frame_parse, _}` → `0x1`, `{:hpack_decode, _}` →
  `0x9`.
- **The peek loop itself** ([F15](CONFORMANCE_FINDINGS.md#f15)). It now
  refuses a client `PUSH_PROMISE`, a zero-increment connection
  `WINDOW_UPDATE`, and `WINDOW_UPDATE`s whose running total passes 2^31-1
  — **and applies F23's idle-stream rule**, which the plan did not
  anticipate: `http2/5.1/{1,2,3}` and `6.4/2` send their frame before any
  HEADERS, so the codec that holds that rule never starts and there is no
  replay to fall through to.

The historical 4-case `differing` block is kept below as the record of what
the peek used to ignore:

| case | what it sends | reverse | forward |
|---|---|---|---|
| `http2/6.9/1`, `6.9.1/2` | `WINDOW_UPDATE` overflowing the flow-control window | GOAWAY | **timeout** |
| `http2/8.2/1` | a client `PUSH_PROMISE` | GOAWAY | **timeout** |
| `http2/3.5/2` | an invalid connection preface | GOAWAY, then close | **close with no GOAWAY** |

One cause: the peek *ignores* every connection-level frame it does not
need, so the case waits out its timeout.

### What moved, and what it was

The first measurement of this suite, on 2026-08-23, was **92 / 54 / 1**
with **9** differing cases. Both halves of the improvement have to be
attributed separately, because they came from different changes and the
two runs were not measured from the same tree — the 92/54 run was from a
feature-branch worktree at `31aa27bd`, this one from `main` @ `562d3d12`
(dirty):

- **9 cases** — `generic/5/1`, `http2/8.1.2.3/{1,2,4,5,6,7}`,
  `http2/8.1.2.6/{1,2}` — are [F16](CONFORMANCE_FINDINGS.md#f16) and
  [F17](CONFORMANCE_FINDINGS.md#f17), fixed in the codec, so they moved on
  both doors.
- **5 cases** — `http2/6.5.2/{1,2,3,4}` and `http2/6.9.2/3`, the SETTINGS
  half of [F15](CONFORMANCE_FINDINGS.md#f15) — moved because
  `H2FrameRouter.validate_settings/1` is now called in the peek loop
  ([http2_handler.ex:791](../lib/alternera_proxy/proxy/http2_handler.ex#L791)).
  That landed in `4d0d550f`, which is an ancestor of `main` but **not** of
  the sha the 92/54 baseline ran at — so it is not part of the F16–F18
  work, it is a change the old baseline simply predates.

`refuse_connection/3`'s blanket `GOAWAY(HTTP_1_1_REQUIRED)` — predicted to
give the wrong error code all over the matrix — barely fires, and nothing
in `hpack/*`, `4.2`, `5.1/4`, `5.4.1` or `6.7` ever differed, so the
peek's PING handling and its HPACK decode of the first HEADERS are not the
problem the original plan expected them to be.

Whether to fix it by teaching the peek to validate (a handful of inline
checks) or by deleting the second endpoint altogether (a codec that starts
at byte 0 and resolves its upstream at the first HEADERS) is
[H2SPEC_FORWARD_PLAN.md](H2SPEC_FORWARD_PLAN.md) §3.2's open question; a
block of nine argues for the cheap fix.

### The forward run pins the tenant's outbound protocols, on purpose

For the two baselines to differ by the DOOR, they have to agree on
everything else, including the upstream leg. Both suites use an HTTP/1.1
origin. The reverse door sends a plaintext reverse site through the
H2→H1 bridge from the first request (feature 026 FR-022); the forward
door first tries the H2 holder's **h2c prior-knowledge** dial and, since
[F14](CONFORMANCE_FINDINGS.md#f14) was fixed on 2026-11-21, falls back to
the bridge when the origin answers with HTTP/1.1 (before, it 502d). The
forward runner still narrows the tenant's `allowed_outbound_protocols` to
`[http1]` for the duration and restores it afterwards, so the bridge
engages from the first request there too. The report records it
under `observations.upstream_leg`.

### Three ways an h2spec-forward run refuses to be recorded

h2spec writes its JUnit only when the whole suite finishes, so an aborted
run is already an error. What it does *not* catch is a run that completed
against a door that was not answering — and on this suite that is not
hypothetical, it is what finding F13 looked like.

1. **The preflight.** One raw h2c exchange through the whole chain before
   the 147: preface, SETTINGS, wait for the ACK, then `GET /` with
   `:authority`, and the origin's request count must go up. Each failure
   shape gets its own sentence — a connection closed with zero bytes is an
   unauthenticated source, `GOAWAY(HTTP_1_1_REQUIRED)` is the tenant's
   inbound protocol list, a missing ACK is F13 regressing, a 502 is
   `/etc/hosts` or the SSRF allowlist (and the runner resolves the name to
   say which).
2. **The origin survived.** Checked after the run, as in the probe suites.
3. **Uniform timeout.** More than 80 % of executed cases timing out is
   refused as a report. The reverse baseline has 22 timeouts in 147 (15 %);
   the pre-fix F13 run had 43 in 44 (98 %). Skipped for selections under 20
   cases, where all-timeouts can be legitimate.

### Blast radius, measured

147 sequential connections, ~3 minutes. Every refused connection is one
`[Http2Handler] refusing H2 connection` info line. The relay's source
`127.0.0.3` is IP-authed, so no `AuthRateLimiter` exposure. Between 62 and
86 requests reach the origin depending on how far each case gets.

⚠️ **A mid-run `dial tcp <gateway>:18081: i/o timeout` discards the run.**
Seen once in four runs on Docker Desktop: h2spec opens 147 connections
back to back through the VM's NAT and one SYN gets dropped. The JUnit is
all-or-nothing, so the runner reports `status: "error"` and the completed
cases survive only in the `.log`. Re-run it.

## testssl baselines (2026-08-22)

Both scans ran from `ghcr.io/testssl/testssl.sh:3.2` (version 3.2.4)
against the dev instance on this box.

### `testssl-ingress` — 134 findings, 131 passed, 3 failed, 0 skipped (~80 s)

(2026-08-24: 134 / 130 / 3 / **1** — `serverDefaults/cert_chain_of_trust`
went red and is waived, [N8](CONFORMANCE_FINDINGS.md#n8); see "Trust
anchors" above.)

| Finding | Severity | Attribution |
|---|---|---|
| `serverDefaults/cert_extlifeSpan` — "3650 days" | HIGH | **real** — `@default_validity_days` 3650 → **365** on 2026-08-24; applies to newly minted endpoint certificates, so the case stays red on an instance until its persisted certificate is rotated |
| `serverDefaults/cert_chain_of_trust` — "chain incomplete" (since 2026-08-24) | CRITICAL | **waived**, N8 |
| `serverDefaults/cert_revocation` — "Neither CRL nor OCSP URI provided" | HIGH | `[fixture]` |
| `fs/FS_KEMs` — "No KEMs offered" | LOW | **waived**, [N10](CONFORMANCE_FINDINGS.md#n10) — the listener prefers `X25519MLKEM768`, but the probe never sends an ML-KEM key share. Was **real** (and mislabelled `[scanner]`) until the F28 rebuild |

- **`cert_extlifeSpan` is a real finding.**
  `SSL.EndpointCertificateProvisioner` minted the endpoint certificate
  with `@default_validity_days 3650`. Ten years is far outside anything a
  public CA would issue and outside what testssl considers acceptable.
  Nothing external validates this certificate — it is fingerprint-pinned
  or simply trusted — so it was not urgent. **Changed to 365 on
  2026-08-24.** The default only reaches newly minted certificates: an
  instance keeps its persisted endpoint certificate until the operator
  rotates it, and the case stays red there until then.
- **`FS_KEMs` was labelled a scanner artifact until 2026-08-24. It is
  not: testssl is right, and the label was drawn from a probe run against
  the wrong process** ([F28](CONFORMANCE_FINDINGS.md#f28)). The proxy
  container's BEAM links OpenSSL **3.0.20**, whose `crypto:supports()`
  lists **no KEMs**, so `ssl:groups(:default)` there carries no
  `x25519mlkem768` and neither listener can offer a post-quantum key
  exchange. The original evidence — "an OTP handshake pinned to
  `supported_groups: [:x25519mlkem768]` completes" — was gathered on the
  **host**, which links OpenSSL 3.5.6 and does support it. Same OTP 29,
  same `ssl` 11.7.3, different `libcrypto`. **Fixed 2026-08-24** by moving
  all three images from bookworm to trixie (OpenSSL 3.5); the case stays
  red on any instance until that instance rebuilds and restarts, because
  the running BEAM offers what its own libcrypto supports. **After the
  rebuild the case is still red — now genuinely as a `[scanner]`
  artifact.** The listener negotiates `X25519MLKEM768` by default
  (`openssl s_client` from a host with OpenSSL 3.5 says so, and an
  in-container OTP client pinned to that group connects). testssl misses
  it for a reason worth knowing: it offers the group but only sends a
  key share for a group numbered `> 256` when that group is **first** in
  `supported_groups`, and its curve loop always has undetected legacy
  curves ahead of the ML-KEM entries — so the share never goes out, and
  our server answers with a group it has a share for instead of a
  HelloRetryRequest. Same case, same label, opposite truth on either side
  of the rebuild: read [F28](CONFORMANCE_FINDINGS.md#f28) before changing
  it.

Everything else is green, and rather more of it than expected: OTP 29's
default cipher suites are all AEAD (no CBC, no RSA key exchange, no 3DES,
no RC4, no export/NULL), so `LUCKY13`, `SWEET32`, `BEAST`, `ROBOT`,
`FREAK`, `DROWN`, `POODLE` and the obsolete-cipher lists pass without any
configuration. `secure_client_renego` also passes — OTP disconnects after
repeated renegotiation attempts.

Worth reading rather than counting (`observations.highlights`):

- `clientAuth: optional` + `clientAuth_CA_list: empty` — **the 029 wire
  contract, observed from outside.** The ingress requests a certificate
  and advertises no CAs, which is exactly what lets fingerprint-pinned
  client certificates be sent at all.
- `ALPN: http/1.1` — no `rpsr/1`, because `:secure_relay` is not licensed
  on this instance. A licensed instance should show it.
- `cipher_order: NOT a server cipher order configured` — INFO, so it
  passes. Setting `honor_cipher_order` is a live option, not a defect.
- `sessionresumption_ticket: not supported` / `TLS_session_ticket: no --
  no lifetime advertised`, while `sessionresumption_ID: supported`. The
  ingress **does** issue TLS 1.3 stateless tickets (feature 029); testssl
  probes ticket resumption the TLS 1.2 way, so this is a blind spot in
  the scan, not a regression in the proxy.

### `testssl-reverse` — 160 findings, 155 passed, 5 failed, 0 skipped (~76 s)

| Finding | Severity | Attribution |
|---|---|---|
| `fs/FS_TLS12_sig_algs` — list includes `RSA+SHA1` | LOW | **real** — **FIXED 2026-08-27**, [F34](CONFORMANCE_FINDINGS.md#f34) |
| `serverDefaults/cert_revocation` | HIGH | `[fixture]` |
| `headerResponse/HSTS` — "not offered" | LOW | `[fixture]` — **green since 2026-08-24**, `OkUpstream` sends the header |
| `vulnerabilities/BREACH` — "gzip deflate HTTP compression detected" | MEDIUM | `[fixture]` — **green since 2026-08-24**, `OkUpstream` no longer compresses |
| `fs/FS_KEMs` | LOW | **waived**, [N10](CONFORMANCE_FINDINGS.md#n10) |

- **`FS_TLS12_sig_algs` was a real finding — fixed on 2026-08-27**, see
  [F34](CONFORMANCE_FINDINGS.md#f34) for the measurement and the fix. In
  short: OTP's supported list, with TLS 1.3 enabled, keeps RFC 8446's SHA-1
  *legacy* schemes and uses them for the TLS 1.2 handshake signature too, so
  a client whose offer held nothing better got an `RSA+SHA1`
  ServerKeyExchange. Both front doors now pin `signature_algs` (TLS 1.3
  defaults minus the two SHA-1 schemes) and `signature_algs_cert` (OTP's
  full list, so peer certificates are judged as before).
  Two notes carried over from the 2026-08-24 triage, because they still
  matter:
  - The reverse door showed it and the ingress did not **because of the
    certificates**, not the listeners: testssl's RSA walk only reaches its
    last round when the served chain's own signatures stay covered by the
    narrowing offer (RFC 5246 §7.4.2), which an EC-CA-issued RSA leaf does
    and an RSA-CA-issued one does not.
  - ⚠️ Pin the TLS **1.3** default list, never the TLS 1.2 one: the latter
    has no TLS 1.3 scheme, so it makes either door refuse every
    ECDSA/Ed25519 certificate over TLS 1.3 with `insufficient_security`.
  What the fix does not reach: a TLS 1.2 client that omits
  `signature_algorithms` altogether still gets SHA-1, by RFC 5246
  §7.4.1.4.1's mandated default, below OTP's option layer. testssl always
  sends the extension, so the suite is green either way.
- `HSTS` and `BREACH` were the run's own upstream talking, not the
  listener: the in-process `OkUpstream` sent no HSTS header and Bandit
  compressed its responses by default. They said nothing about the
  proxy's TLS, so on 2026-08-24 the fixture was changed to send
  `Strict-Transport-Security` and to not compress (`http_options:
  [compress: false]`), and both are green. Not a waiver: the cases still
  grade the real response path, the origin just stopped tripping them.
- **`cert_chain_of_trust` passes, and that is a positive result.** The
  scanner trusts only the run's root CA while the site serves a leaf
  signed by an intermediate, so a green here means the listener really
  did serve the chain it was given. Confirmed independently with
  `openssl s_client -showcerts`: two certificates, leaf +
  `AlterneraProxy Conformance Intermediate CA`.
- `ALPN_HTTP2: h2` and `overall_grade: A+`.

### Blast radius, measured

A default ingress scan opened **264 connections** in 83 s.
`ConnectionAdmission` reported `pending_handshakes: 0` before and after,
with `total_admitted` and `total_released` equal on both sides — **no
handshake-token leak** across several hundred deliberately failed
handshakes, which is the most sustained test of that path so far.

Other effects worth knowing before running one:

- Roughly a dozen HTTP probes earn a 407 and feed `AuthRateLimiter`,
  whose threshold is 10 failures per IP per minute. A scan can therefore
  block **credential evaluation** for the scanner's source address for a
  minute. From docker that address is the gateway; from a native run it
  is `127.0.0.1`, which would also throttle a developer's own basic-auth
  requests briefly. Harmless to the scan itself, which is why `-h` is off
  for the ingress.
- The reverse listener logs a warning per refused handshake, and a scan
  makes hundreds (SSLv2/SSLv3/TLS 1.0 probes, unsupported ciphers). Noisy
  but expected.
- No `certificate_errors` rows: those are written only for a
  presented-but-unmatched client certificate, and testssl presents none.

## http11probe-reverse baseline (2026-08-24, after F1–F5/F9/F10/F11/F25/F26)

**213 cases, 159 passed, 0 failed, 54 skipped, ~58 s.**

**Every scored case passes.** `compliance`, `malformed-input`,
`normalization`, `smuggling`, `cookies` and `web-sockets` are all clean.

The three that were red here on 2026-08-23 were closed on 2026-08-24:
`SMUG-CHUNK-BARE-SEMICOLON` and `SMUG-CHUNK-EXT-INVALID-TOKEN` by parsing
the chunk-extension grammar in full — which **reversed** the F1 decision not
to, see that finding for why — and `SMUG-CHUNK-LF-TRAILER` (`0\r\n\n`) by
refusing a trailer section that cannot become valid instead of buffering it
until the client gives up ([F25](CONFORMANCE_FINDINGS.md#f25)).

⚠️ **A run of this suite immediately after another suite can show a block of
`COMP-*` cases failing with `502 protocol_not_allowed`.** That is the
previous run's tenant-settings restore not yet visible to the proxy, not a
regression — re-run and it clears. It is worth knowing because the failures
land on ~20 unrelated compliance cases and look alarming.

The suite's own headline counts the tool's `Warn` verdicts as passes, and so
does this report. The published grid does **not**: its `passed` column is
strict passes only.

| category | total | passed | failed | unscored |
|---|---|---|---|---|
| compliance | 69 | 58 | 0 | 11 |
| smuggling | 87 | 64 | 3 | 20 |
| malformed-input | 26 | 25 | 0 | 1 |
| normalization | 5 | 4 | 0 | 1 |
| web-sockets | 5 | 5 | 0 | 0 |
| cookies | 12 | — | — | 12 |
| capabilities | 9 | — | — | 9 |

**Moved 121 → 137 → 145 → 152 → 156 on 2026-08-23**, in four steps, all with
zero new failures.

Step four (run `c1fbecef`, **4 fixed**) is
[F5](CONFORMANCE_FINDINGS.md#f5) and [F11](CONFORMANCE_FINDINGS.md#f11):
request-line syntax refused at the reverse door, and no interim `100 Continue`
to an HTTP/1.0 client.

```
compliance/COMP-ASTERISK-WITH-GET       compliance/COMP-VERSION-LEADING-ZEROS
compliance/RFC9112-2.3-INVALID-VERSION  compliance/COMP-NO-1XX-HTTP10
```

One case MOVED without changing verdict: `MAL-H2-PREFACE` (`PRI * HTTP/2.0`)
answered `400` before and answers `505` now. The corpus accepts either, and
505 is the truer one — the preface is a well-formed request line naming a
version this listener does not speak.

Step three (run `c12f30af`, **7 fixed**) is
[F3](CONFORMANCE_FINDINGS.md#f3)/[F4](CONFORMANCE_FINDINGS.md#f4): field-name
and field-value syntax, and a US-ASCII request target, refused at the reverse
door. Every one of these was previously *forwarded with a 200*.

```
compliance/RFC9112-5-EMPTY-HEADER-NAME  compliance/RFC9112-5.1-OBS-FOLD
malformed-input/MAL-CONTROL-CHARS-HEADER  malformed-input/MAL-NUL-IN-HEADER-VALUE
malformed-input/MAL-NON-ASCII-URL       malformed-input/MAL-URL-OVERLONG-UTF8
smuggling/SMUG-BARE-CR-HEADER-VALUE
```

Step two (run `da2b8c7f`, **8 fixed**) is [F9](CONFORMANCE_FINDINGS.md#f9):
an absent or malformed `Host` now answers `400` instead of `421`, and an
oversized request *line* answers `400` instead of `431`.

```
compliance/RFC9112-7.1-MISSING-HOST     compliance/COMP-HOST-EMPTY-VALUE
compliance/COMP-HOST-WITH-USERINFO      compliance/COMP-HOST-WITH-PATH
compliance/RFC9112-3-CR-ONLY-LINE-ENDING  malformed-input/MAL-H2-PREFACE
malformed-input/MAL-LONG-METHOD         smuggling/SMUG-MULTIPLE-HOST-COMMA
```

Step one (run `81fd48a5`, **16 fixed**) is the chunked/`Content-Length`
grammar — [F1](CONFORMANCE_FINDINGS.md#f1),
[F10](CONFORMANCE_FINDINGS.md#f10) and candidate #6:

```
compliance/RFC9112-6.1-CL-PLUS-SIGN     smuggling/SMUG-CL-NEGATIVE-ZERO
malformed-input/MAL-CHUNK-EXT-64K       smuggling/SMUG-CHUNK-BARE-CR-TERM
smuggling/SMUG-CHUNK-EXT-{CR,CTRL,LF}   smuggling/SMUG-CHUNK-HEX-PREFIX
smuggling/SMUG-CHUNK-LEADING-SP         smuggling/SMUG-CHUNK-LF-TERM
smuggling/SMUG-CHUNK-MISSING-TRAILING-CRLF
smuggling/SMUG-CHUNK-NEGATIVE           smuggling/SMUG-CHUNK-SIZE-PLUS
smuggling/SMUG-CHUNK-SIZE-TRAILING-OWS  smuggling/SMUG-CHUNK-SPILL
smuggling/SMUG-CHUNK-UNDERSCORE
```

The smuggling category is the one that matters and it went 48 → 64 passing,
3 failing — all three deliberate at the time. **All three were closed on
2026-08-24** (chunk-ext grammar + [F25](CONFORMANCE_FINDINGS.md#f25)), so the
category is now 67/67.

Who answered: **87 forwarded** (the origin), **114 refused** (us), **3
mixed**, **9 silent**. Nine cases hang to the probe's per-case timeout. The
split started at 108 forwarded / 91 refused, so **21 cases moved from "we
passed it on" to "we refused it"** — that migration, not the pass count, is
what these fixes were actually for.

### Where that puts us, honestly

At **136** strict passes (156 − 20 warnings; it was 101 at the start of the
day) we are past Nginx (118), Envoy (119) and HAProxy (121), and well clear
of Caddy (90), Traefik (87) and Pingora (67). Two caveats keep that honest: the exact
rank is not restated because this run has `observations.grid = null` (the
position has not been recomputed since the 34th-of-46 measurement at 101),
and the structural caveat below has not gone away — most of the grid is
servers answering directly, which is an easier problem than forwarding.

That ranking needs one structural caveat before it means anything.
**Most of the grid is servers answering directly**, and a server has only
two options: accept or reject. Nginx, HAProxy and Envoy are in the grid
with the request terminated in Lua, njs or a `direct_response` — they
never forward anything, so the failure mode this corpus is mostly about
("you passed malformed bytes to somebody else") is not available to them.
The only entries that actually forward to a separate origin are **Traefik
(87)** and **Pingora (67)**, and we are ahead of both.

The second caveat runs the other way: both of those forward to a *strict*
Go or Rust origin, whose own `400`s count as their passes. Ours refuses
nothing, by design (above). So this number is measured against a
deliberately harsher setup than the grid's proxy entries, and a strict
rank comparison flatters them.

### What the baseline means

**Groups B and most of C below are now fixed** — this section describes the
38-failure baseline as it was measured, and is kept because the grouping is
what the remaining 22 are still sorted by. Group B is gone entirely
([F1](CONFORMANCE_FINDINGS.md#f1) + [F10](CONFORMANCE_FINDINGS.md#f10)), as
are the chunk-shaped members of C.

The 38 failures fell into four groups, and the `forwarded`/`refused` tag
is what separates them.

**A. We answered, with the wrong status** — **all FIXED 2026-08-23**
([F9](CONFORMANCE_FINDINGS.md#f9)) (7 cases, `refused`):

  * `RFC9112-7.1-MISSING-HOST`, `COMP-HOST-EMPTY-VALUE`,
    `COMP-HOST-WITH-USERINFO`, `RFC9112-3-CR-ONLY-LINE-ENDING`,
    `MAL-H2-PREFACE` — we send **421**. RFC 9112 §3.2 wants `400`; `421`
    is the reverse listener's *unknown-host* contract (feature 026)
    bleeding into the *absent* and *malformed* host cases.
  * `MAL-LONG-METHOD` — **431** for a 200-byte method, which is not a
    header-fields problem.
  * `MAL-CHUNK-EXT-64K` — **502**.

**B. We forwarded a bad chunk line and blamed the upstream** — **all 7 FIXED
2026-08-23** (7 cases, `refused` with **502**): `SMUG-CHUNK-{UNDERSCORE, HEX-PREFIX,
MISSING-TRAILING-CRLF, SPILL, NEGATIVE, BARE-CR-TERM, LF-TERM}`. The
origin could not frame what we sent and closed; we told the client the
upstream was unreachable. This is [F1](CONFORMANCE_FINDINGS.md#f1) seen
from the other side.

**C. We forwarded what the RFC says to reject** — **all but four FIXED
2026-08-23** ([F1](CONFORMANCE_FINDINGS.md#f1),
[F3](CONFORMANCE_FINDINGS.md#f3), [F4](CONFORMANCE_FINDINGS.md#f4),
[F9](CONFORMANCE_FINDINGS.md#f9); what is left is the version/target group
[F5](CONFORMANCE_FINDINGS.md#f5) and the two deliberate chunk-ext cases)
(14 cases, `forwarded`, origin answered 200): `RFC9112-5.1-OBS-FOLD`,
`RFC9112-5-EMPTY-HEADER-NAME` (`: value`), `COMP-VERSION-LEADING-ZEROS`
(`HTTP/01.1`), `COMP-HOST-WITH-PATH`, `COMP-ASTERISK-WITH-GET`,
`SMUG-BARE-CR-HEADER-VALUE`, `SMUG-MULTIPLE-HOST-COMMA`,
`SMUG-CHUNK-{BARE-SEMICOLON, EXT-INVALID-TOKEN, EXT-CTRL, EXT-CR,
SIZE-TRAILING-OWS}`, `MAL-{CONTROL-CHARS-HEADER, NON-ASCII-URL,
NUL-IN-HEADER-VALUE, URL-OVERLONG-UTF8}`. Five more
(`RFC9112-6.1-CL-PLUS-SIGN`, `SMUG-CHUNK-SIZE-PLUS`,
`SMUG-CHUNK-LEADING-SP`, `SMUG-CL-NEGATIVE-ZERO`) are the same shape but
`origin-unframed`.

**D. Ours alone** (2 cases):

  * `COMP-NO-1XX-HTTP10` — we send `100 Continue` to an **HTTP/1.0**
    client. RFC 9110 §10.1.1 MUST NOT. Nothing differential could have
    found this; no other proxy was asked.
  * `SMUG-CHUNK-EXT-LF` and `SMUG-CHUNK-LF-TRAILER` hang to the timeout
    rather than deciding.

New findings are written up as
[F9–F11](CONFORMANCE_FINDINGS.md) and the four places this suite
contradicts the garden are in that file's summary.

### Blast radius, measured

  * 213 sequential connections, one at a time, in ~80 s. The pool,
    `StreamBudget` and listener admission are untouched.
  * ~~**Three `logs/error.log` lines per run**, all `[ExchangeBuffer]
    QUARANTINED poison row`~~ — **fixed 2026-08-23 as a side effect of
    [F3](CONFORMANCE_FINDINGS.md#f3)**: a NUL and an overlong-UTF-8 sequence
    in forwarded headers that Postgres text cannot hold meant those three
    exchanges were **not recorded at all** — a smuggling-shaped request is
    exactly the one you would want in the log. Refusing the requests at the
    door means they never reach the recorder. Measured either side of the
    fix: **3 poison rows before, 0 after**. That was
    [F8](CONFORMANCE_FINDINGS.md#f8)'s sibling: F8 was the retry loop, this
    was the loss.
  * ~140 exchanges recorded in the System Test tenant, zero rule
    executions (now pipeline executions).
  * Ten cases hold a connection open for the full 5-second per-case
    timeout. One or two cases per run occasionally fail to *connect* at
    all shortly afterwards; those are re-run once and the retry is
    recorded in `observations.retried` (see "When a case cannot be
    executed").

### When a case cannot be executed

A case the probe could not connect for is reported as `Error`, and the
tool drops it from its own `scored` denominator — so one flaky connect
silently moves the score a run-to-run diff is supposed to hold still.
Errored cases are therefore re-run once, and the retry is recorded rather
than absorbed: `observations.retried` lists what was re-run, what
resolved and what did not. `HTTP11PROBE_RETRY=0` switches it off.

More than five unexecutable cases is reported as a run **error** instead
of a matrix: that is what a listener which stopped accepting looks like,
and it would otherwise be recorded as a clean run with fewer failures.
The same applies if the origin dies mid-run — every later case becomes a
`502` the proxy produced, which reads like a wall of findings and is not
one.

## http11probe-forward baseline (2026-08-24, after F1–F5/F7/F9–F12/F25/F26)

**213 cases, 158 passed, 0 failed, 55 skipped, ~58 s.** `COMP-METHOD-CONNECT`
is the 55th skip rather than a failure: it is WAIVED
([N4](CONFORMANCE_FINDINGS.md#n4), register
`AlterneraProxy.Conformance.Waivers`), because CONNECT is the forward port's
whole purpose and the case cannot go green without breaking it. The reverse
door does not tunnel, answers 405 and genuinely passes, so the waiver is
forward-only.

**Both HTTP/1.1 doors are now 0 failed.** The `differs-from-reverse` set is
three cases — `COMP-METHOD-CONNECT`, `RFC9112-2.3-HTTP09-REQUEST` and
`MAL-H2-PREFACE`. A waiver means "not a failure", NOT "not a difference": the
doors really do differ on CONNECT, and the annotation still says so.

The measurement below is the 2026-08-23 run, kept for the trajectory it records.

**213 cases, 155 passed, 4 failed, 54 skipped, ~75 s** (run `13fa89a5`). 134
strict passes. It was 116/43/54 at the start of the day — **39 cases fixed,
zero new failures**, in three steps.

Who answered: **85 forwarded**, **116 refused**, **3 mixed**, **9 silent**
(it started at 119 forwarded / 80 refused).

**Superseded 2026-08-24: 158 passed, 1 failed.** The three chunk cases below
were closed at both doors (chunk-ext grammar + [F25](CONFORMANCE_FINDINGS.md#f25)),
leaving `COMP-METHOD-CONNECT` as the only red — so the sole remaining
difference between the two doors is the one that is supposed to exist. The
rest of this section is kept as the record of how the doors were brought into
agreement.

**The two front doors now agree.** Three of the four remaining failures are
the same deliberate three the reverse door has (`SMUG-CHUNK-BARE-SEMICOLON`,
`SMUG-CHUNK-EXT-INVALID-TOKEN`, `SMUG-CHUNK-LF-TRAILER`). The fourth is
`COMP-METHOD-CONNECT` — [N4](CONFORMANCE_FINDINGS.md#n4), a forward proxy
answering `200 Connection established` to CONNECT is doing its job, and the
reverse listener's `405` for the same bytes is equally correct. That is the
one difference between the doors that is supposed to exist.

Getting there took three steps, all measured on this suite:

  * **130/29** — [F7](CONFORMANCE_FINDINGS.md#f7) field-line syntax and
    [F12](CONFORMANCE_FINDINGS.md#f12) head limits (+15).
  * **152/7** — [F5](CONFORMANCE_FINDINGS.md#f5) request-line version and
    target syntax (+9).
  * **155/4** — [F9](CONFORMANCE_FINDINGS.md#f9) Host-field syntax (+3).
  * **158/1** (2026-08-24) — the chunk-extension grammar and
    [F25](CONFORMANCE_FINDINGS.md#f25) trailer-section refusal (+3), leaving
    only [N4](CONFORMANCE_FINDINGS.md#n4).

Earlier in the day this suite was where the [F3](CONFORMANCE_FINDINGS.md#f3)
scope decision showed its cost: 26 of 29 failures carried
`differs-from-reverse`, and the set GREW every time the reverse door got
stricter (`MAL-LONG-METHOD` and `MAL-MANY-HEADERS` were reported as NEW
failures without anyone touching this door). That widening is what made the
decision worth revisiting; F7 records how far it was narrowed and what
deliberately stayed lenient.

The section below is the ORIGINAL 116/43 measurement, kept because the
"lenient about header grammar, strict about the request line" split it
describes is what the fixes above closed:

**Forwarded here, refused at the reverse listener** (9 cases, all red):
`RFC9112-5-HEADER-NO-COLON`, `RFC9112-5-INVALID-HEADER-NAME`,
`RFC9110-5.6.2-SP-BEFORE-COLON`, `COMP-WHITESPACE-BEFORE-HEADERS`,
`COMP-VERSION-MISSING-MINOR`, `COMP-VERSION-WHITESPACE`,
`MAL-NON-ASCII-HEADER-NAME`, `MAL-LONG-HEADER-NAME`,
`MAL-LONG-HEADER-VALUE`. This is [F7](CONFORMANCE_FINDINGS.md#f7) and
[F12](CONFORMANCE_FINDINGS.md#f12) measured normatively: the lenient
front-door peek drops colon-less lines and passes the rest through, where
`ReverseProxy.Ingress` answers `400`/`431`.

**Refused here, forwarded (or silent) at the reverse listener** (3
cases): `RFC9112-2.2-BARE-LF-REQUEST-LINE` and
`RFC9112-2.3-HTTP09-REQUEST` — the peek treats a bare-LF or version-less
request LINE as fatal, which the reverse listener's `decode_packet` does
not. Both still pass; the doors just reach the pass differently.

**Green here for the wrong reason** (4 cases, and this is the one to read
carefully): `RFC9112-7.1-MISSING-HOST`, `COMP-HOST-EMPTY-VALUE`,
`RFC9112-3-CR-ONLY-LINE-ENDING` and `MAL-H2-PREFACE` **pass** on the
forward door while failing on the reverse one. Not because the forward
door is better — because there is no site lookup, so
[F9](CONFORMANCE_FINDINGS.md#f9)'s `421` never happens and the answer
lands inside what the RFC allows. Fixing F9 turns those four green on the
reverse door too.

**One correct behaviour scored as a failure:** `COMP-METHOD-CONNECT`
answers `200 Connection established`, because on this port CONNECT is the
proxy's job. The probe scores it as a server would (`400/405/501`). See
[N4](CONFORMANCE_FINDINGS.md#n4) — read it as "the forward door is a
forward proxy", not as a defect.

### Why the probe's forward door is a different topology

`TestContext.HostHeader` is the address the probe connected to, and a
forward proxy **dials `Host`**. Point the probe at the relay and the
proxy dials the relay — a loop by construction, which
`SelfLoopGuard` does not catch because the port is not ours. A
pipeline cannot fix it either: a transforming pipeline makes the
forwarder rebuild the header block from its parsed view, which erases the
leniency the suite exists to measure.

The way out is **split-horizon naming** — one name, one port, two
addresses:

```
probe (container) ─► http11probe:P ─(--add-host …:<gateway>)─► host:P   the relay
                                                                     └─► :8888 from 127.0.0.3
proxy: Host: http11probe:P ─► /etc/hosts 127.0.0.5 … ───────► 127.0.0.5:P   the origin
```

Two details that are load-bearing rather than incidental:

  * `--add-host <name>:host-gateway` is **not** used. On Docker Desktop
    29.6 the literal `host-gateway` alias resolves to an IPv6 gateway
    address while `host.docker.internal` resolves to IPv4, so the probe
    would connect somewhere the relay is not listening. The gateway is
    resolved from inside a container first, as `TestsslRunner` does.
  * On Linux the relay binds the **docker bridge gateway**, not
    `0.0.0.0`: the origin holds the same port on another address, and a
    wildcard bind would collide with it.

## Reading an http-garden-reverse run

Every case row carries, for each proxy, its classification and the raw
bytes it emitted — enough to triage without re-running anything.

**Classification** comes from the emitted bytes, not from a parse:

| kind | meaning |
|---|---|
| `refused` | the proxy answered a response itself; the bytes start with `HTTP/` |
| `forwarded` | at least one request reached the echo |
| `unparseable` | bytes reached the echo, but no HTTP parser can read them as a request stream |
| `silent` | nothing came back |

**Tags** on a red say which kind of finding it is:

| tag | meaning | triage |
|---|---|---|
| `[alone-lenient]` | we forwarded what **every** reference refused | the request-smuggling shape. Highest priority. |
| `[unparseable]` | we emitted bytes no reference parser can read, and no reference did | same family: an upstream cannot agree with us about framing it cannot parse |
| `[invalid]` | a request we emitted breaks the garden's own validity rule (tchar names, no CR/LF/NUL in values) | a header-injection primitive if any hop is lenient |
| `[alone-strict]` | we refused what **every** reference forwarded | interop, not security: real clients others serve get a 400 from us |
| `[alone]` / `[minority]` | our cluster is not one of the largest, in neither direction | read the bytes |
| `[poisoned]` | the canary after the case did not round-trip | the payload left a connection or pooled upstream broken — worse than the case itself |
| `[transport]` | we could not be reached at all | the proxy, not the payload |
| `[unreachable]` | a **reference** could not be reached; the case is a `skip` | environment, not evidence |
| `[tied]` / `[lenient]` | annotations on a **pass** | context, not a finding |

Tags are evaluated in that order, and the first four outrank the cluster:
a reference being down invalidates the *comparison*, but it does not make
our connection un-poisoned.

**The classification distinction is load-bearing.** The garden's own
`categorize_discrepancy` returns `OK` when both sides parse to zero
requests — which happens both when a proxy refused and when it forwarded
something unparseable. Taking that verdict at face value scored "we
forwarded a `+5` chunk-size verbatim" and "haproxy answered 400" as
agreement, hiding two of the loudest findings the suite exists to catch.
`HttpGardenReport` classifies from raw bytes for exactly this reason.

**Then read `observations.quirks`.** It is a probed, machine-written
description of how lenient each proxy's parser is — and it is where
findings live that the matrix *cannot* show, because the same quirk
normalisation that makes the comparison fair also absorbs the difference.
The `Connection` header below is the worked example.

## http-garden-reverse baseline (2026-08-23, after F1–F5)

> ⚠️ **Read the canary column before reading the scores.** If a run reports
> `CANARY FAILED: alternera_proxy` on every case, it measured **nothing** —
> all 53 are scored red no matter what each case did, and the per-case
> `refused`/`forwarded` verdicts in the log still look plausible, so it reads
> like a mass regression when it is not. The known cause is a leftover
> `outbound_protocol_preference: :http2` on the tenant: the HTTP/1.1 door's
> H1→H2 bridge then dials the HTTP/1.1-only garden echo with h2c prior
> knowledge and the echo receives HTTP/2 frames. The runner warns about it
> before the run (`Fixtures.warn_upstream_protocol_steering/2`); set the
> preference back to `http1`. (This note used to name F14, which is on the
> HTTP/2 path the garden never takes.)

53 cases, **51 passed / 0 failed / 2 waived** (the two were counted as
failures until they were waived on 2026-08-27 — same behaviour, same case
count, see [N1](CONFORMANCE_FINDINGS.md#n1) and
[N6](CONFORMANCE_FINDINGS.md#n6)) (run `8d35c0b7`). It was
42/11 on 2026-08-22, stable across three full runs with an identical failing
set. Three steps since, all with zero new failures beyond the one below:
[F1](CONFORMANCE_FINDINGS.md#f1)'s chunk-size grammar fixed **all five**
chunk-size cases and turned one new case red on purpose
([N6](CONFORMANCE_FINDINGS.md#n6)),
[F3](CONFORMANCE_FINDINGS.md#f3)/[F4](CONFORMANCE_FINDINGS.md#f4) fixed
`trophy/10-cr-in-value` and `ours/obs-fold`, and
[F2](CONFORMANCE_FINDINGS.md#f2)/[F5](CONFORMANCE_FINDINGS.md#f5) fixed
`trophy/09-comma-chunked`, `trophy/25-te-te` and `ours/version-1-32`.

**Both cases that remain are red on purpose** — `trophy/16-bare-lf-head`
([N1](CONFORMANCE_FINDINGS.md#n1)) and `ours/trailing-space-chunk-size`
([N6](CONFORMANCE_FINDINGS.md#n6)), each one where we are alone in the
strictest SAFE option. Nothing addressable is red.
Garden pinned at `b417e806`; references haproxy, nginx_proxy and pound, all
built from source on aarch64.

Runtime is a few minutes. The dominant cost is the garden's per-recv silence
window (it reads until a timeout rather than to a content length), paid once
per proxy per case plus once per canary, so it scales with cases × proxies
rather than with bytes.

Failures by group: `trophy` 1/24, `ours` 1/14, **`probe` 0/15** — we
disagree with nobody about an ordinary request, which is the result that
makes the rest worth reading.

Every struck-through row below is **fixed** — kept in the table because what
we USED to do is the clearest statement of what the grammar now refuses. Only
the two live rows (`trophy/16-bare-lf-head`, `ours/trailing-space-chunk-size`)
are still red, and both deliberately.

| case | tag | what we do |
|---|---|---|
| ~~`trophy/03-cr-in-chunk-ext`~~ **fixed** | `alone-lenient` | forwarded `2\r\r;a` as a chunk-size line, including the smuggled `GET /bad_path/pwned` behind it; all three references 400 |
| ~~`trophy/25-te-te`~~ **fixed** | `alone-lenient` | forwarded two `Transfer-Encoding: chunked` headers unchanged; all three 400 |
| ~~`trophy/09-comma-chunked`~~ **fixed** | `alone-lenient` | forwarded `Transfer-Encoding: ,chunked` and framed the body as chunked; haproxy 400s, nginx 501s (pound also forwards, but emits something different) |
| ~~`trophy/10-cr-in-value`~~ **fixed** | `invalid` | forwarded bare CR inside a header value; haproxy and nginx 400, pound 500s |
| ~~`ours/plus-chunk-size`~~ **fixed** | `unparseable` | accepted and forwarded `+5` as a chunk size |
| ~~`ours/minus-chunk-size`~~ **fixed** | `unparseable` | accepted and forwarded `-0` |
| ~~`ours/tab-chunk-size`~~ **fixed** | `unparseable` | accepted and forwarded `\t5` |
| ~~`trophy/24-ws-chunk-size`~~ **fixed** | `unparseable` | accepted and forwarded `           0` |
| ~~`ours/obs-fold`~~ **fixed** | `unparseable` | forwarded an obs-fold continuation verbatim; haproxy joins it to one value, pound drops it, nginx 400s |
| `trophy/16-bare-lf-head` | `alone-strict` | 400 a bare-LF request head that all three references accept and normalise |
| ~~`ours/version-1-32`~~ **fixed** | `alone` | forwarded `HTTP/1.32` verbatim; nginx normalises it to `HTTP/1.1`, haproxy and pound 400 |
| `ours/trailing-space-chunk-size` | `alone-strict` | **NEW, and deliberate:** we 400 `5 ` where haproxy normalises it away, nginx re-frames to Content-Length and pound forwards it verbatim — three safe behaviours and one unsafe, and ours is the strictest safe one. See [N6](CONFORMANCE_FINDINGS.md#n6) |

### What the baseline means

> Each of these is written up with its code location, the fix and the cases
> that verify it in
> **[CONFORMANCE_FINDINGS.md](CONFORMANCE_FINDINGS.md)**. Everything below
> describes the ORIGINAL 42/11 baseline — all nine addressable cases in it
> are now fixed; it is kept because the root-cause grouping is the useful
> part.


Four of the eleven are one root cause. `H1ChunkedDecoder.parse_chunk_size/1`
is `Integer.parse(String.trim(hex_part), 16)`, and `Integer.parse/2` accepts
a leading sign while `String.trim/1` eats surrounding whitespace — so `+5`,
`-0`, `\t5` and `           0` are all read as chunk sizes and the line is
then forwarded **verbatim**. RFC 9112 §7.1 is `1*HEXDIG`. A hop that reads
it strictly and a hop that reads it our way disagree about where the body
ends, which is the definition of a desync.

`trophy/09` and `trophy/25` were the same shape one layer up:
`chunked_final_te?/1` took the last comma-separated token, so `,chunked`
read as chunked, and the header went upstream unchanged for the next hop to
disagree about.

`trophy/16` (`alone-strict`) is the opposite direction and is arguably
correct: `Http1Head.malformed_first_line?/1` refuses bare-LF heads on
purpose, and RFC 9112 §2.2 only *permits* a recipient to accept them. Worth
knowing, not worth fixing.

### The finding the matrix cannot show

`probe/connection-named-hop` is **green**, and the interesting thing about
it is in `observations.quirks`:

```
alternera_proxy  added=[X-Forwarded-For, X-Forwarded-Host, X-Forwarded-Proto]
                removed=[X-Forwarded-For, X-Forwarded-Host]
haproxy         added=[]  removed=[connection]
nginx_proxy     added=[]  removed=[connection]   trashed=[Host]
pound           added=[]  removed=[X-Forwarded-For]
```

Both haproxy and nginx probe as `removed=[connection]`. We do not — we
forward the client's `Connection` header verbatim. Measured directly:

```
through us:       Connection: keep-alive, X-Hop   X-Hop: secret   Keep-Alive: timeout=5
through haproxy:  connection: X-Hop               x-hop: secret   keep-alive: timeout=5
```

haproxy strips the standard tokens from `Connection` (and the header
entirely when only those remain); neither proxy strips the
connection-*named* hop header. The case is green because the quirk
normalisation absorbs exactly this difference — which is the point of
reading the quirks table, and the reason it is in `observations`.

An open question this raises, not measured by the suite: a client's
`Connection: close` reaching a **pooled** upstream connection asks the
origin to close a socket `H1ConnectionPool` intends to reuse.

### Blast radius, measured

Across three full runs — 53 cases each, plus ~60 quirk probes per run and a
canary after every case — the proxy logged **nothing** to `logs/error.log`
attributable to the suite (the only entries in the window are an unrelated
hourly staleness-checker error), and **zero** canaries failed: no payload
left a connection or a pooled upstream in a broken state. The reverse path
has no `AuthRateLimiter` exposure at all, and ingress refusals log a warning
without writing rows.

Fixtures unwind cleanly even when the run fails early: a failed first
attempt (a malformed `external-services.yml`) still deleted its site,
removed its containers and restored `reverse_proxy_enabled`.

## Reading an http-garden-forward run

Everything above applies. Two additions:

* **`[differs-from-reverse]`** on a case means its verdict differs from the
  newest full `http-garden-reverse` report in the same reports directory
  (status, or the leading tag of a failure); the detail ends with what the
  other door did (`| reverse listener: pass`). Passes get the tag too — a
  case red on the reverse door and green here is just as interesting.
  `observations.reverse_baseline` names the report compared against
  (`missing: true` when there is none); the annotation never changes a
  verdict or a count.
* **`target.via`** records the relay: the driver reached
  `host.docker.internal:18888`, the proxy saw the connection from
  `HTTP_GARDEN_SOURCE_IP`.

## http-garden-forward baseline (2026-08-23, after F1–F5/F7/F9–F12)

53 cases, **51 passed / 0 failed / 2 waived** (failures until the
2026-08-27 waivers; the same two cases as the reverse door, waived with the
same reasons), ~8 min, zero canary failures
(run `55bc08a3`, confirmed identical by a second run). It was 38/15 on
2026-08-22 and 44/9 mid-day. Same garden pin and references as the reverse
baseline. Run from this tree against the dev server on `:8888`, attributed to
the System Test tenant via `127.0.0.3`.

**This is now byte-for-byte the reverse baseline**: the same 51 pass, and the
same two are red — `trophy/16-bare-lf-head` ([N1](CONFORMANCE_FINDINGS.md#n1))
and `ours/trailing-space-chunk-size` ([N6](CONFORMANCE_FINDINGS.md#n6)), both
deliberate. The `differs-from-reverse` set is empty.

The narrative below is the mid-day 44/9 measurement, kept because it is the
clearest statement of what the two doors used to disagree about:

**This run is where the scope decision becomes measurable.** Seven cases went
green: the five chunk-size cases ([F1](CONFORMANCE_FINDINGS.md#f1), in the
shared `H1ChunkedDecoder`) and `trophy/09-comma-chunked` +
`trophy/25-te-te` ([F2](CONFORMANCE_FINDINGS.md#f2)). F2 is a FRAMING rule,
so it is enforced at both doors on purpose — a body-boundary disagreement is
dangerous whichever port it arrived on. One case went red,
`ours/trailing-space-chunk-size`, which is [N6](CONFORMANCE_FINDINGS.md#n6)
arriving here exactly as it did on the reverse door.

The nine that remain are **two deliberate** (`trophy/16-bare-lf-head` = N1,
`ours/trailing-space-chunk-size` = N6) and **seven tagged
`differs-from-reverse`** — six [F7](CONFORMANCE_FINDINGS.md#f7) field-syntax
cases plus `ours/version-1-32` ([F5](CONFORMANCE_FINDINGS.md#f5)). Every one
of those seven is a reverse-door fix that this door did not take, which is
the F3 scope call working as intended and not a regression. Note that the
`differs-from-reverse` set GREW from four to seven as the reverse door got
stricter: `ours/obs-fold`, `trophy/10-cr-in-value` and `ours/version-1-32`
joined it without anyone touching this door.

The table below is the ORIGINAL 2026-08-22 measurement, when only four cases
were red on this door alone:

| case | tag | what the forward door does | reverse door |
|---|---|---|---|
| `trophy/14-colon-less-line` | `unparseable` | forwards `Te\nst: test` verbatim — a bare LF inside a field name, which no parser reads as a request stream; every reference 400s | `400` |
| `trophy/20-nul-header-line` | `unparseable` | forwards a NUL-bearing field line verbatim; every reference 400s | `400` |
| `trophy/06-high-byte-header-name` | `invalid` | forwards `Header\x85: value` verbatim; every reference 400s | `400` |
| `ours/space-before-colon` | `alone` (**silent**) | reads `Content-Length : 34` as a 34-byte body, then **waits for bytes the client never sends** — nothing comes back inside the garden's window; haproxy and nginx 400, pound forwards | `400` |

The first three are the "accept leniently, forward verbatim" shape from
F1–F4, one layer up: a field line our parser *drops* from its own view is
still on the wire for the next hop to interpret. `ours/space-before-colon`
is the same primitive in the other direction — we believe a body is coming
that the client and every strict hop agree does not exist — and on a keep-
alive connection that is where a desync starts. Written up as
[F7](CONFORMANCE_FINDINGS.md#f7).

**Predictions that missed, and why** (from
[HTTP_GARDEN_FORWARD_PLAN.md](HTTP_GARDEN_FORWARD_PLAN.md) §6):

* `ours/tab-first-header` was predicted red and is **green on both
  doors**: its payload has no `Host` at all (`\tContent-Length: 1` is the
  first line), so the forward path answers `400` for the missing target —
  alongside haproxy and nginx. The tab-prefix leniency the case was written
  for is real (measured by hand with a `\tHost: a` line: forwarded verbatim,
  `Content-Length` honoured) but this corpus case cannot show it.
* `ours/absolute-form-foreign` was predicted `alone-strict` and is a
  **tied pass**: we `502` (`elsewhere.example` does not resolve; the SSRF
  guard logs `dns_resolution_failed`), haproxy `400`s, nginx and pound
  forward. Routing by the request-target's authority is the correct forward-
  proxy behaviour (RFC 9112 §3.2.2).

**Quirks.** The forward door adds nothing (`added=[]`: no `X-Forwarded-*`,
which is reverse-only code), removes nothing the probe can see, and does not
trash `Host`. `Connection` is still forwarded — and on a forward proxy that
is the RFC 9110 §7.6.1 MUST, so F6 has its louder case here.

### The finding the matrix cannot show, forward edition

Recording. The reverse door refuses `trophy/06` before anything is
recorded; the forward door forwards it and then **records** it, and the
`\x85` in the header name is not UTF-8. Postgrex raises
`DBConnection.EncodeError` on the bulk insert, `RecordingRetry.classify/1`
has no clause for it and answers `:retriable`, and `ExchangeBuffer` has been
retrying that batch once a second ever since — 500+ warnings in
`logs/debug.log` by the time the run finished, and the rows sharing the
batch never land. One request with one high byte. Written up — and fixed
the same day, with retry now bounded for every recording buffer — as
[F8](CONFORMANCE_FINDINGS.md#f8).

### Blast radius, measured

One full run plus one aborted by its own preflight (a real echo-readiness
race, fixed: the runner now waits for the echo to *answer*, not for the
published port to accept). `logs/error.log` in the window holds the expected
SSRF warning for `elsewhere.example` and nothing else attributable to the
suite; no `407`s, no rate-limit blocks, zero poisoned canaries. Fixtures:
the only tenant write is the protocol list; the relay and echo container are
removed on every exit path, including the preflight refusal.

### Known wart

`observations.quirks_degraded` reports
`pound: added-headers: ValueError: Unexpected number of responses`. Pound
does not answer the garden's `DELETE / HTTP/1.1` probe, and upstream's
`get_added_headers` raises rather than degrading. The driver catches it per
probe and falls back to "no added headers", which is correct for pound; the
degradation is recorded rather than hidden.

## When a run aborts

`autobahn-server` writes `index.json` when the fuzzer finishes **or** when
a connection fails, so a run that dies partway through still yields the
cases it completed. Only a run with no `index.json` at all is
`status: "error"`; the console output is written to the `.log` artifact on
that path specifically so there is something to read, and the error quotes
how far wstest got and what it said as it died.

### Why `autobahn-client` runs in slices

The fuzzingserver writes its master report only when the testee calls
`/updateReports`, which happens after the LAST case — so a testee that
dies partway through discards **everything** it had already done. It does
die: two of three early full runs ended with

```
wstest produced no index.json (exit 0) after 264 case(s); wstest last said:
Connection to ws://host.docker.internal:8080 failed (User timeout caused
connection failure.)
```

at different case numbers (264 and 300), with a third run completing all
517 — so it is probabilistic, not a limit being hit.

**What it is not:** `netstat -s -p tcp` showed `0 listen queue overflow`,
so this is *not* the `kern.ipc.somaxconn = 128` SYN-drop class that the
h2spec dial timeout below belongs to, despite looking identical. The proxy
logged nothing at all, so the connection never reached it. That leaves
Docker Desktop's VM networking, which this role loads about twice as hard
as `autobahn-server`: every case crosses it once for
`testee → host.docker.internal:8080` and again for
`proxy → 127.0.0.1:9001 → fuzzingserver`, the second through docker's
userland port forwarder. `autobahn-server`, which publishes no port, has
never failed this way. On Docker Desktop for Mac the published port cannot
be avoided — container IPs are not routable from the host.

So the runner does not try to prevent it; it limits the blast radius.
The client role runs the suite as **13 slices**, one per Autobahn case
family, each with its own fuzzingserver container and report directory,
merged at the end. A blip now costs one slice, and the log tells you which
one to re-run:

```
[autobahn-client] 1 of 13 slice(s) produced no report (9.*) — re-run just
those with --cases "9.*". This run is recorded as covering only the slices
that completed, so it is not diffed against a full run.
```

A partial run keeps its cases and records `incomplete_slices` in
`observations`. Its `selection` becomes the slices that actually
completed, so the run-to-run diff will not compare it against a full run
and report the missing families as "fixed". `--cases` overrides the
slicing: the patterns you pass become the slices, one each.

h2spec is the opposite: it writes its JUnit report only when the whole
suite finishes, so a run
that dies partway through yields no per-case results at all: the JSON report
carries `status: "error"`, `cases: []` and `total: 0`, with the diagnosis in
`error` and the partial console output in the `.log` artifact. Count the
`✔` / `×` lines in that log to see how far it got.

Fixtures are still torn down — the nested `after` blocks run on the error
path, so the reverse site, the certificate and the tenant's
`reverse_proxy_enabled` flag are all restored before the error is reported.
That is why the teardown lines appear *above* the error in the console; it
is not evidence that teardown raced the run.

The abort seen in practice is a dial timeout from inside the container:

```
Error: dial tcp 192.168.65.254:8443: i/o timeout
```

That address is Docker Desktop's host gateway and the timeout is a TCP
connect that never completed — not a protocol failure, and nothing the proxy
answered. h2spec opens ~150 connections back to back, macOS ships
`kern.ipc.somaxconn` at 128, and a burst that overflows the listener's accept
backlog is discarded by the kernel as a SYN drop (the same class as the
`:etimedout` "collapse" documented for the load tests). It is intermittent —
consecutive runs on the same box pass with identical counts — so **re-run
before investigating**. If it turns frequent, raise the backlog
(`sudo sysctl -w kern.ipc.somaxconn=1024`) or space the runs out rather than
looking for a bug in the codec.

## Adding a suite

1. Add the suite to `AlterneraProxy.Conformance.suites/0`, including
   `requires:` for anything external it needs (`[:docker]`, or `[]` when
   the runner bundle is enough).
2. Write `conformance/suites/<id>.exs` — the file name must equal the
   suite id, which is what `run_conformance.sh` dispatches on — plus a
   runner module under `lib/alternera_proxy/conformance/` that sets up
   fixtures, executes, parses and writes the JSON report. `H2specRunner`
   is the template; `Conformance.Fixtures` already provides the tenant
   flags, certificate and reverse site, and restores whatever it changed.
3. If the suite needs a binary that CAN be bundled, add it to the
   Dockerfile `runner` stage; if it cannot, declare the requirement in
   step 1 and the Observatory will grey the suite out where it is missing.
   A prerequisite too big to bundle *or* pull (the garden's from-source
   reference proxies) gets a `*_prepare.sh` script and a runner preflight
   that names it — never a build inside a timed run.
4. The Observatory picks it up from the registry: trigger picker, schedule
   options, MCP `list_conformance_suites`.

Case ids are parsed by `Conformance.case_section/1` and ordered by
`Conformance.case_sort_key/1`, which handle both slash- and dot-separated
numbering and compare numeric segments as numbers — a new suite normally
needs no UI change at all.
