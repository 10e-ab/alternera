# Plan — HTTP Garden as an Observatory conformance suite

> **Status of this document:** a dated decision record (2026-08-22). The
> operator documentation is [CONFORMANCE_TESTING.md](CONFORMANCE_TESTING.md);
> code cites this file by section number for the reasoning behind specific
> choices.

Date: 2026-08-22. Answers the planning brief (since deleted).
**BUILT the same day — the suite is implemented, tested and has a live
baseline; see §12 for where the build differed from this plan, and
[CONFORMANCE_TESTING.md](CONFORMANCE_TESTING.md) for the operator doc and
the baseline.** **The §9 step-1 spike was run first — see §11 for what it
confirmed, what it changed, and the three findings it produced.** §0–§10 are
the plan as written before the spike, kept because the reasoning is still the
reasoning; where the spike overrode a decision, §11 says so and §0 carries a
pointer. Facts marked **(verified)** were checked against this tree,
the garden source at `b417e806` (cloned 2026-08-22), or by running our
parsers on the garden's own payloads (`§8`); **(predicted)** means "replace
with the first baseline". The testssl plan (since folded into
[CONFORMANCE_TESTING.md](CONFORMANCE_TESTING.md)) was the model.

## 0. Decisions in one screen

> Suite id: the plan below calls it `http-garden`; it **shipped as
> `http-garden-reverse`** once a forward-port sibling was planned. See §12.
>
> **Phase 2 is done:** `http-garden-forward` was built and baselined on
> 2026-08-22 — [HTTP_GARDEN_FORWARD_PLAN.md](HTTP_GARDEN_FORWARD_PLAN.md).
> ⚠️ The forward mechanics sketched in §4 below (a `rewrite_host`
> pipeline step) were **proven wrong** while building it; that paragraph
> carries the correction.

| # | Question | Decision |
|---|---|---|
| 1 | Observatory suite at all? | **Yes — one suite, `http-garden`, whose cases are a curated payload corpus** (the garden's transducer trophies + its quirk probes + our own seams) and whose verdict is the garden's own `categorize_discrepancy` against a small set of reference transducers. Not a fuzzer; the REPL stays a manual tool. §1 |
| 2 | External service or image? | **External** (`external-services.yml`, address `host.docker.internal`, port 8080). No image of ours. Cross-payload contamination — the one thing an image-restart would hide — is made visible instead, with a canary after every case. §3 |
| 3 | Which listener? | **Reverse plain `:8080`**, site hostname **`a`** (the garden's default `Host: a`, and a valid single-label hostname **(verified)**), product-default site policy. The forward port is phase 2 — and it matters, because it is reached by a different, more lenient parser **(verified, §8)**. §4 |
| 4 | Where does the echo run? | **In a container we build (`garden-tools`), published on loopback `127.0.0.1:56062`**; the site's fixed upstream points at it. Same image runs the driver. `requires: [:docker]`, nothing else. §3 |
| 5 | Which services? | **Three reference transducers: `haproxy`, `nginx_proxy`, `pound`** (small C builds). No origins at all in v1 — transducer-vs-transducer is the comparison that measures a proxy. Built by a separate `prepare` step, never inside a run. §5 — **all three verified to build on aarch64, §11.1.** |
| 6 | What is a finding? | A case is **red when our emitted request stream is RFC-invalid by the garden's own rule, or when we are in a minority cluster** among {us + references}. Everything else is pass; the raw bytes every transducer emitted are in the case detail. `[alone]`, `[invalid]`, `[poisoned]` tags attribute the red. §2 — **AMENDED by the spike: a fourth tag `[unparseable]` and outcome-aware grouping are REQUIRED, see §11.2.** |
| 7 | Blast radius | Reverse path has **no `AuthRateLimiter` exposure (verified)**; ingress refusals WARN-log but write no rows; forwarder 400/502s write failure rows; pooled-upstream poisoning is the real risk and the canary measures it. §7 |
| 8 | Expected discrepancies | **Predicted from running our parsers on the trophy payloads**: ~8 red, of which 3 are High-risk garden classes (`\r` in chunk-size whitespace, signed chunk sizes, `,chunked` forwarded verbatim). §8 |

## 1. One suite, a corpus, and the garden's own judge

The garden has no cases. Its REPL takes a payload, sends it through each
transducer to an echo, parses what came back with a strict reference
parser, and tells you which servers *disagree*. Three ways to make that an
Observatory run were on the table:

- **(a) manual only** — REPL sessions, findings filed by hand. No regression
  signal; the first session finds things, the tenth finds nothing because
  nobody runs it. Rejected as the primary mode, kept as the manual mode.
- **(b) a suite with invented cases** — the option chosen, with the
  invention kept honest: the corpus is not ours. Its backbone is the
  **25 transducer payloads in `TROPHIES.md`** — each a bug the garden found
  in a real proxy, with a risk rating and the RFC it violates — plus the
  **~15 probes `probe_quirks.py` sends** (missing Host, duplicate headers,
  HTTP/0.9, `SLUDGE` method, `a-b` header, …) and a short list of **our own
  seams** (D15 colon-less line, obs-fold, `Content-Length : n`, absolute
  form, `HTTP/1.32`). ~50 payloads, each with an id that never changes.
- **(c) observations without pass/fail** — tempting because a discrepancy
  is not a defect, but it produces a run nobody reads. The fix is not to
  drop the verdict; it is to make the verdict's attribution explicit (§2)
  and to put the raw evidence in the row.

Why transducers, not origins, as the reference set: the garden's `fanout |
grid` compares how *origins* parse what a transducer emitted. That measures
origins. What measures a proxy is `parsed_roundtrip` of the transducer
itself — the garden's parser reading the bytes the proxy put on the wire —
compared across proxies. `generate_grid`/`generate_clusters` are generic
over `Server` **(verified)**, so pointing them at `TRANSDUCER_DICT` is a
one-line driver, not a fork. The echo is theirs, the parser is theirs, the
discrepancy categories are theirs; only the corpus and the verdict rule are
ours, and both are documented in the report.

## 2. What a case is

**Corpus** — `AlterneraProxy.Conformance.HttpGardenCorpus` (Elixir, so ids
and bytes are unit-tested and the driver is corpus-agnostic; the runner
writes it to JSON for the container, the Autobahn `fuzzingclient_spec`
pattern):

| group | source | ids |
|---|---|---|
| `trophy` | TROPHIES.md §Transducer Bugs, payload verbatim, numbered as upstream numbers them | `trophy/03-cr-in-chunk-ext-ws`, `trophy/23-cl-and-te`, … |
| `probe` | the requests `probe_quirks.py` sends | `probe/missing-host`, `probe/http-0-9`, `probe/dup-header`, `probe/method-sludge`, `probe/method-hash`, `probe/header-name-translation`, `probe/post-no-length`, `probe/persistence`, `probe/removed-x-forwarded-for`, … |
| `ours` | seams this tree is known to have (§8) | `ours/colon-less-line`, `ours/obs-fold`, `ours/space-before-colon`, `ours/absolute-form`, `ours/absolute-form-foreign`, `ours/version-1-32`, `ours/bare-lf-head`, `ours/get-with-body` |

Slash-separated ids so `Conformance.case_section/1` yields the group and
the existing UI groups them; the trophy number keeps file order.

**Verdict** — computed in Elixir (`HttpGardenReport`, unit-tested) from
what the Python driver reports per case:

- per reference transducer: the garden's `ErrorType` for (us, ref) —
  `OK`, `RESPONSE_DISCREPANCY` (both rejected, different status — the
  garden's grid treats this as agreement and so do we), `TYPE_DISCREPANCY`
  (one forwarded, one refused), `REQUEST_DISCREPANCY` (both forwarded
  different things), `STREAM_DISCREPANCY`, `INVALID`;
- `our_valid`: whether every request the garden parsed out of *our* emitted
  bytes passes `HTTPRequest.is_valid()` (tchar names/method, no
  CR/LF/NUL in values) **(verified rule)** — computed on our stream alone,
  because `categorize_discrepancy` returns `INVALID` if *either* side is
  invalid and that would blame us for a reference's sins;
- the cluster partition of {us + refs} from `generate_clusters`, and the
  raw bytes each transducer emitted (or the raw refusal), capped per
  transducer.

| status | rule |
|---|---|
| `fail` | `our_valid == false` → detail `[invalid] …`; **or** we are not in a largest cluster → `[alone]` when our cluster is a singleton, `[minority]` otherwise |
| `pass` | we are in a largest cluster (ties count) |
| `skip` | a reference transducer refused the connection or the canary before the case failed (environment, not evidence); detail names which |

`detail` always carries, per transducer, the garden's `ErrorType` and the
emitted bytes (`repr`, ≤ 300 bytes each) so a red row is triageable in the
expanded view without re-running anything. The references' mutual
disagreement is recorded too — when haproxy and nginx disagree with each
other, "we agree with haproxy" is a weaker green and the detail says so.

Why "largest cluster" and not "majority" or "RFC": three references cannot
produce an RFC verdict, and the trophies show the references *are* wrong
sometimes (nginx accepts bare-LF chunk terminators and says it will not
fix it). The rule is deliberately modest: red means "look at this", the
detail says who did what, and a deliberate policy that stays red is
attributed in the baseline the way Autobahn `6.1.2` and testssl `FS_KEMs`
are. The diff, not the count, is the product.

**Quirks** — the garden normalizes away benign differences (added/removed
headers, duplicate-header joining, `-`→`_`) using `quirks.yml`, which
upstream ships **empty for every transducer (verified)**. The driver
therefore probes each participating transducer with `diagnose_quirks`
(callable on a `Transducer` directly; the CLI's `--servers` only accepts
origins **(verified)**) and sets the attributes in memory before the
corpus runs. Ours go into `observations.quirks` — a machine-written
description of our leniency, and the first thing to read after the
matrix. (`forward_headers: true`, the site default, will show up as
`added-headers: [x-forwarded-for, x-forwarded-proto, x-forwarded-host]`
and `removed-headers: [X-Forwarded-For]` because we append to the chain —
expected, absorbed by normalization, and a reason the baseline should
also record one run with `forward_headers: false` so the parser is
measured without the policy.)

**Selection** — `--cases` accepts group names and id globs
(`trophy probe`, `trophy/2*`, `ours/*`); the runner filters the corpus
before writing it, so unselected cases are genuinely not run and the
worker's selection-aware diff holds without change.

## 3. Topology: external transducer, containerized driver, containerized echo

```
 garden-tools container ──driver.py──► host.docker.internal:8080 ──► AlterneraProxy reverse listener
 (compose network, docker.sock)   │                                        │ site "a", fixed_upstream
                                  ├──► haproxy:80 ─┐ (each has its own      ▼
                                  ├──► nginx_proxy ├─ in-container echo)  127.0.0.1:56062 ◄── echo container
                                  └──► pound       ┘                       (garden-tools image, published on loopback)
```

- **`external-services.yml`** gets one entry, written by the runner into
  the vendored checkout (gitignored):
  `alternera_proxy: {x-props: {role: transducer, address: host.docker.internal, port: 8080, timeout: 1.0}}`.
  `x-props.address` bypasses the bridge-IP lookup and nothing in `tools/`
  touches `.container` **(verified)**, so an external service is fully
  functional. `timeout` is the garden's per-recv silence window (default
  0.5 s for transducers); 1.0 s because our hop adds Docker Desktop's
  host-gateway path twice (driver→us, us→echo).
- **The driver runs in a container** on `http-garden_default` with
  `/var/run/docker.sock` mounted (targets.py enumerates the network's
  containers via the API) and the checkout mounted at `/garden`. This is
  the macOS workaround from the handoff; it is also what makes the
  Linux Observatory box and this Mac identical. Image `garden-tools`:
  `python:3.13-slim` + `docker pyyaml tqdm` (pyproject says `>=3.13`
  **(verified)**, the README's "3.12+" is stale) — built by `prepare`,
  ~60 MB, no compiler.
- **The echo is the garden's `tools/echo_server.py`**, run from the same
  image with `-p 127.0.0.1:56062:56062`. It answers `200` with the raw
  received bytes as the body **(verified)**, which is the whole
  measurement. Running it on the host would need a host Python ≥ 3.12
  (anaconda's 3.12.2 is on PATH here, but the runner contract is
  `requires: [:docker]` and nothing else).
- **Why not an image of ours**: the only thing it would buy is restarting
  the proxy between payloads. We do not want that — a payload that leaves
  a pooled upstream worker mid-request is a finding, not noise. The driver
  sends a **canary** (`GET / HTTP/1.1\r\nHost: a\r\n\r\n`, must round-trip
  as exactly one parsed request) after every case and the case that
  preceded a failed canary is marked `[poisoned]` and red. That is the
  Autobahn lesson applied up front: the blind spot is state carried across
  connections, and the matrix is made to show it.
- **Compose project name** must be `http-garden` (the network name is
  hard-coded as `http-garden_default` **(verified)**): vendor at
  `conformance/vendor/http-garden/` so the directory name supplies it, or
  set `COMPOSE_PROJECT_NAME`. Either; the runner sets the env var anyway.

## 4. Listener, site, and the forward-port question

**Reverse plain `:8080`, one site, hostnames `["a"]`** (verified valid:
single label, `[a-z0-9]`), `upstream 127.0.0.1:56062`, policy defaults
(`preserve`, `forward_headers: true`). With the hostname equal to the
garden's default Host, `requires-specific-host-header` stays false and the
driver never rewrites `host:` lines in payloads — several trophies
deliberately malform the Host, and `adjust_host_header` would destroy
them **(verified: it regex-replaces the whole line)**.

What the plain listener does with the corpus **(verified by reading
`Ingress`)**: head parsed by `Http1RequestParser` (`:erlang.decode_packet`)
→ `400` on its parse errors, `421` on unknown/missing Host, `405` CONNECT,
`431` > 64 KiB, `408` after 30 s; otherwise dispatch to
`H1PoolForwarder`, which **parses the same bytes again** with
`Http1Head` and its own framing checks (§8). The garden's `allows-http-2`
probe (prior-knowledge preface) will be answered `421` (the preface parses
as a request with no Host) — correct, we have no h2c on the plain
listener.

**The forward port is phase 2, and the plan should say why it is worth
one.** Origin-form requests to `:8888` are what the forward proxy handles
all day, and there the **lenient parser is the only parser**: the five
payload classes the reverse ingress refuses (colon-less lines, NUL lines,
`Content-Length : n`, tab-prefixed first header, `\x85` in a name) are
forwarded **verbatim** on the forward path while the proxy's own view
drops or re-reads them — the "proxy believes X, backend sees Y" shape that
every High-risk transducer trophy has. ⚠️ **The mechanics sketched here were wrong, and the
build says so** ([HTTP_GARDEN_FORWARD_PLAN.md](HTTP_GARDEN_FORWARD_PLAN.md)
§2–§3): a `rewrite_host` pipeline step makes the forwarder rebuild the request head
from its parsed view, erasing exactly these five findings, so the echo is
reached by resolving `a` to loopback instead; and the driver's connection
arrives as `127.0.0.1` (a real tenant's IP identity), so the identity comes
from a source-bound relay in the runner's BEAM rather than a proxy user on
the docker gateway. What survived: `port: <ours>` in
`external-services.yml`. Same driver, same corpus,
suite id `http-garden-forward`. Not in v1 because it needs auth fixtures
the conformance `Fixtures` module does not have yet, and because the
reverse run will already be a wall of new information.

## 5. Services, building, and the `prepare` step

Every garden image compiles its target from source under clang-19 +
ASan/UBSan at `-O0` **(verified, soil Dockerfile)**. Three small C
transducers are the v1 reference set:

| service | build | why |
|---|---|---|
| `haproxy` | `make` from a pinned SHA, OpenSSL/PCRE2 | strictest mainstream H1 parser; the reference most trophies cite |
| `nginx_proxy` | `auto/configure && make` | the lenient mainstream one (documented bare-LF acceptance) — disagreement between these two is itself informative |
| `pound` | autotools | tiny, independent parser, third vote |

Not in v1: `envoy` (bazel, hours), `apache_traffic_server` (large),
`go_stdlib_proxy` (bootstraps Go from source), `squid` (moderate; a good
fourth once the first three build). aarch64 is a **risk, not a known**:
upstream says "untested", the soil image's `$(uname -m)` plumbing suggests
it is expected to work, and nothing here has been built yet (no garden
image exists locally **(verified)**). The fallback if a reference fails
to build is to drop it from `HTTP_GARDEN_REFS` — the verdict rule works
with two.

**Building is a `prepare` step, never part of a run**: a first build is a
base-image pull plus three from-source compiles — tens of minutes at
best — and a run that sometimes takes 40 minutes longer than usual is
exactly the failure mode the worker's port timeout exists to catch.

- `conformance/http_garden_prepare.sh`: clone `narfindustries/http-garden`
  at the **pinned SHA** (`@garden_sha` in the runner, `b417e806` today)
  into `conformance/vendor/http-garden` (gitignored; re-clone if the SHA
  moved), `docker build` the `garden-tools` image, `garden.sh build
  $REFS`. Idempotent; prints what it built.
- The run checks `docker image inspect http-garden-<ref>` for every
  reference and `garden-tools`, and writes `status: "error"` with
  "run conformance/http_garden_prepare.sh" when any is missing. The
  Observatory cannot prepare — documented as the suite's one manual
  prerequisite (Autobahn's docker image pulls itself; these cannot).
- `docker compose up -d $REFS` at run start (fast once built), and the
  runner stops only what it started — a developer who left them up keeps
  them.

The pinned SHA is part of `selection`-adjacent provenance, not of
`selection`: it goes in `observations.garden_sha` and the report's
`runner` field (`docker garden-tools @ b417e806 refs=haproxy,nginx_proxy,pound`).
A SHA bump is a deliberate re-baseline, like a testssl image bump.

## 6. Runner shape

- `AlterneraProxy.Conformance.HttpGardenRunner` — `opts_from_env/1`
  (`HTTP_GARDEN_REFS`, `HTTP_GARDEN_ECHO_PORT` 56062,
  `HTTP_GARDEN_TIMEOUT_MS` 15 min, `HTTP_GARDEN_VENDOR_DIR`,
  `CONFORMANCE_REVERSE_HTTP_PORT`, the usual API/tenant vars); preflight
  (images present, vendored SHA matches, reverse port reachable from a
  container via `host.docker.internal` — the testssl `getent` trick);
  fixtures (`with_reverse_proxy_enabled` → `with_protocols([:http1],
  [:http1])` → echo container → `with_site(["a"], upstream 127.0.0.1:port)`
  — Autobahn's exact stack with the echo as the upstream); write
  `external-services.yml` + the corpus JSON into the reports dir; `docker
  compose up -d`; run the driver container (`--network
  http-garden_default -v docker.sock -v vendor:/garden -v reports:/work`)
  with streamed output and the kill-on-timeout pattern from
  `AutobahnRunner.run_docker/4`; admission/error-log observations before
  and after; read `results.json`; write the report. Local target only
  (`conformance_requires_local_target` stays).
- `AlterneraProxy.Conformance.HttpGardenReport` — pure: driver results →
  cases with the §2 rule, canary poisoning, skip attribution, summary,
  `observations` (our quirks, each reference's quirks, reference mutual
  agreement count, canary failures, garden SHA).
- `AlterneraProxy.Conformance.HttpGardenCorpus` — the payloads, ids, groups,
  upstream risk ratings, and the `selection` filter.
- `conformance/http_garden/driver.py` — ~150 lines, imports from
  `/garden/tools`: loads corpus JSON; probes quirks for every transducer
  in the run; for each case: `parsed_roundtrip` on every transducer in a
  thread pool (the garden's `eager_pmap`), `categorize_discrepancy`
  pairwise vs us, `generate_clusters`, `is_valid` on our stream, raw
  bytes, then the canary; writes `results.json` **incrementally after
  every case** (the Autobahn-client lesson: a container that dies
  mid-run must not take the finished cases with it) and prints one line
  per case for the Observatory log.
- `conformance/http_garden/Dockerfile` — the `garden-tools` image.
- `conformance/suites/http-garden.exs`, registry entry
  (`requires: [:docker]`, target "reverse plain listener, vs reference
  transducers"), `run_conformance.sh` case (needs proxy + dashboard +
  reverse HTTP port, like Autobahn), `.gitignore` for `conformance/vendor/`.
- `docs/CONFORMANCE_TESTING.md`: suite section, "reading an http-garden
  run" (what `[alone]`/`[invalid]`/`[poisoned]` mean, how to open the REPL
  against the same containers for a red row), the baseline.

Runtime **(predicted)**: ~50 cases × 4 transducers in parallel × ~1–2 s
(the garden waits out its silence window on every recv) + a canary each
+ quirk probes (~100 requests per transducer) ≈ 3–5 minutes.

## 7. Blast radius and the blind spot

**Verified against the code paths:**

- `AuthRateLimiter` is not referenced anywhere under `reverse_proxy/` or
  in `H1PoolForwarder` — the reverse path cannot lock anyone out.
- Ingress refusals (`400/421/405/431/408`) are `Logger.warning` each, no
  `http_exchanges` row, no `inbound_connections` row (refusal precedes
  `record_inbound`). A corpus run is ~15 WARN lines; the quirk probes add
  ~10 more. Not the hundreds testssl produced.
- Forwarder `400`s (framing rejections) and `502`s are recorded as failure
  rows with `failure?: true` (bypasses the recording rate gate) in the
  conformance tenant: a few dozen per run, retention handles it.
- **Head-before-body commit (verified):** `send_request_head` goes out
  before `stream_request_body`, and a chunk-decoder error mid-body yields
  a **`502`** to the client and `{:error, reason}` up to the pool. The
  upstream (the echo) has a partial request. The pool must drop that
  worker rather than reuse it — this is the poisoning the canary is for,
  and the reason the status code (502, "upstream", for a client-side
  framing error) is itself a predicted finding.
- Tenant slot admission: one `claim_tenant_slot` per reverse connection;
  a few hundred short connections per run. `ConnectionAdmission.stats()`
  before/after via `:rpc` when `PROXY_NODE` resolves (testssl pattern),
  null otherwise; a non-zero delta is a finding regardless of the matrix.
- Docker Desktop networking flakiness (handoff §2.3) shows up as
  `STREAM_DISCREPANCY` or `ConnectionRefused` on a *reference*, which the
  driver reports as `skip`, never as our red.

**The blind spot, decided up front:** everything the matrix shows is what
reached the echo. What it cannot show: (1) what we *recorded* for a
malformed exchange — a request we forwarded verbatim but parsed
differently is recorded from the parsed view, so the monitor will show a
tidier request than the backend received; the runner cannot check this
automatically, so the baseline walk compares three recorded rows against
their raw bytes by hand; (2) `logs/error.log` — `error_log_bytes_before/after`
when local, and a human reads the delta on the first runs; (3) the
H1→H2 bridge — the echo is H1, so the HPACK-bound paths (`:authority`
with NUL, uppercase names) are not exercised; h2spec owns those.

## 8. Expected discrepancies — measured before the first run

The garden's transducer-trophy payloads and probe requests were fed
through both of our inbound head parsers and the chunk decoder in
isolation (`Http1RequestParser.feed/2`, `Http1Head`, the
`validate_request_head_framing` rules, `H1ChunkedDecoder.feed/2` — all
pure, run on this tree 2026-08-22). The **two-parser seam** is the
headline: on the reverse path the ingress parser runs first and its
verdict wins, the forwarder re-parses the survivors.

### 8.1 Refused by the ingress (never reach the forwarder on `:8080`)

| payload | ingress | forwarder would | on the forward port |
|---|---|---|---|
| `trophy/14` colon-less line `Te\nst: test` | `400 malformed_header` | accept, **drop the line from its view, forward it verbatim** | forwarded verbatim — D15 is a parsed-view drop, not a wire drop |
| `trophy/20` `a:b\r\nc\x00\r\n` | `400` | accept, drop `c\x00` from view, forward verbatim | transducer bug #20 class (High) |
| `trophy/06` `Header\x85: v` | `400` | accept, forward verbatim | #6 class (Medium) |
| server-bug 3 `Content-Length : 34` | `400` | **accept as Content-Length 34** (it trims), forward the line verbatim | the classic space-before-colon desync |
| server-bug 4 `\tContent-Length: 1` first | `400` | accept as Content-Length 1 | same shape |

Garden verdict on `:8080`: we refuse with 400; haproxy refuses; nginx's
behaviour varies per row → `OK`/`RESPONSE_DISCREPANCY` → **pass**. These
five rows are green on the reverse suite and are the argument for the
forward-port suite, where each is a predicted `[invalid]` or `[alone]`.

### 8.2 Accepted by the ingress, refused by the forwarder (400, after routing)

`trophy/01` `Content-Length: 0x10`, `trophy/05` empty CL, `trophy/11` empty
CL then CL, `trophy/22` CL+CL, `trophy/15`/`trophy/23` TE+CL,
`trophy/12` NUL in Host, `probe/http-0-9`, `ours/bare-lf-head` (the
ingress's `decode_packet` accepts LF-only heads and HTTP/0.9 lines; the
forwarder's `malformed_first_line?` then refuses both). All `400` →
agree with haproxy → **pass**. Note for the record: a bare-LF head is
*routed by Host* before it is refused.

### 8.3 Accepted by both and forwarded verbatim — the predicted red

| case | what we do (verified) | garden class | predicted |
|---|---|---|---|
| `trophy/09` `Transfer-Encoding: ,chunked` | `chunked_final_te?` takes the last token → body read as chunked, header forwarded **verbatim** | #9 High: a backend that does not read `,chunked` as chunked sees an unframed body | **`[alone]` or `REQUEST_DISCREPANCY` vs haproxy** |
| `trophy/25` two `Transfer-Encoding: chunked` | both forwarded verbatim, body chunked | #25 Medium | red vs haproxy (predicted to 400) |
| `trophy/10` `\r` in a header value | forwarded verbatim (`reject_forbidden_octets` guards only pipeline-rebuilt blocks) | #10 Medium; the garden's `is_valid` rejects CR in values | **`[invalid]`** regardless of refs |
| `trophy/03` `2\r\r;a` chunk-size line | decoder `String.trim`s the size → accepts, forwards the raw line | #3 High | **`[invalid]`/`[alone]`** |
| `trophy/19`-family `-0`, `+5` chunk sizes | `Integer.parse/2` accepts a sign → accepted, forwarded verbatim (`-0x0` itself is refused, `0x5` refused) | #19 High | red; add `ours/signed-chunk-size` so the exact hole is a case |
| `trophy/24` `           0` chunk size, `\t5`, `5 ` | trimmed, accepted, forwarded verbatim | #24 "None" | red, low value — attribute as policy or fix |
| `ours/obs-fold` | parsed view keeps `X: 1` only; wire carries the fold verbatim | depends on refs (haproxy rejects obs-fold) | red vs haproxy |
| `ours/version-1-32` `HTTP/1.32` | both parsers accept; request line forwarded verbatim | server-bug 5 class, risk None | `RESPONSE`/`TYPE_DISCREPANCY` — likely red, attribute |
| `trophy/02`/`07`/`13`/`17` invalid chunk sizes, bare-LF chunk terminator, extra CRLF | decoder refuses (`invalid_chunk_size` / `missing_chunk_crlf`) **after the head was sent** → `502`, upstream got a partial request | — | green if refs refuse; the **502 vs 400** and the partial upstream request are findings outside the matrix (canary) |
| `trophy/21` `GET` with `Content-Length: 10` and body | body forwarded with its CL | correct | pass |
| `probe/missing-host` | `421` | refs `400` | `RESPONSE_DISCREPANCY` → pass |
| `probe/method-sludge`, `probe/method-hash` | forwarded | haproxy forwards `SLUDGE`, may refuse `GET#` | pass / red-low |

Net prediction: **~8 red of ~50**, three of them High-risk classes
(`,chunked` verbatim, `\r` in chunk-ext whitespace, signed chunk sizes)
that are one-line fixes in `chunked_final_te?`/`parse_chunk_size` once
confirmed, plus the `\r`-in-value forwarding, which is a policy question
(reject at parse, or sanitize verbatim blocks — the latter contradicts the
verbatim-forwarding design and the former is what haproxy does). Nothing
predicted touches the H2 path.

What the first baseline must reconcile: every row above confirmed or
corrected, every red attributed (`real` / `policy` / `reference-is-wrong`),
and the three rows in 8.1 re-run by hand on `:8888` through the REPL to
confirm the forward-port claim before phase 2 is planned.

## 9. Build order (for the implementing session)

1. **Spike first, ~1 hour wall clock, mostly build time** (handoff §5):
   `prepare` by hand — pull `debian:trixie-slim`, build soil + haproxy +
   nginx_proxy + pound on this Mac, build `garden-tools`, `docker compose
   up -d` the three, run the REPL *in the container* and `payload … |
   unparsed_transducer_fanout`. This settles aarch64, the in-container
   REPL, and what a transducer round-trip looks like before any Elixir is
   written. Then add the `external-services.yml` entry by hand against
   the live dev server (site `a` → host echo) and transduce three trophy
   payloads: that is the §8 table's first contact with reality, and it
   should change the plan before it changes the code.
2. `HttpGardenCorpus` + tests (ids unique and stable, every trophy payload
   byte-equal to upstream, selection filtering).
3. `driver.py` against the spike's containers, producing the results JSON
   shape; capture one real results file as
   `test/fixtures/conformance/http_garden_results_sample.json`.
4. `HttpGardenReport` + tests on the fixture: largest-cluster rule, ties,
   `[invalid]` precedence, `[poisoned]`, skip attribution, summary,
   observations.
5. `HttpGardenRunner` + tests (Autobahn's file is the template): env
   mapping, preflight messages, docker args, compose up/stop ownership,
   timeout kill, selection recorded sorted, incremental results read when
   the container died.
6. `prepare` script, `garden-tools` Dockerfile, registry entry, suite
   script, `run_conformance.sh` case, `.gitignore`.
7. Live: run twice; record the baseline with §8 reconciled; file the
   confirmed reds as their own items (they are not part of the suite's
   build); run once with `forward_headers: false` and record the quirks
   delta.

`mix precommit` against a partitioned schema (handoff §2.2) as usual.

## 10. Parked

- **`http-garden-forward`** — §4. Needs an IP-authed proxy user fixture
  and a `rewrite_host` pipeline fixture in `Conformance.Fixtures`.
- **Fuzzing** (`mutations.py`) as a manual, non-baseline mode: the driver
  gains `--fuzz N` and writes discrepancies as observations, never cases.
- **More references** (`squid`, `lighttpd_proxy`, `h2o_proxy`) once the
  first three build; `envoy` only on a Linux box with hours to spare.
- **Origins as a second axis** (`fanout | grid` on what *we* emitted, the
  garden's native mode) — tells you which backends would misread our
  output; useful for triaging a confirmed red, not for the baseline.
- **H2 echo** (`echo_server.py --alpn-h2` exists **(verified)**) to put the
  H1→H2 bridge under the garden — after the H1 reds are understood.


---

## 11. The spike, run 2026-08-22 — results

`§9` step 1, executed end to end on this Mac against the live dev server.
Everything below is measured, not predicted. Scratch artifacts (driver,
corpus, Dockerfile) are in this session's scratchpad; nothing was added to
the repo and every fixture was torn down (§11.6).

### 11.1 What the spike confirms — the plan's risks, retired

| question | answer |
|---|---|
| Does the garden build on Apple silicon? | **Yes.** `http-garden-soil` (clang-19 + gcc-14 + ASan/UBSan, aarch64 alternatives resolved cleanly), then `haproxy`, `nginx_proxy` and `pound` from source, all three green, **zero build errors**, ~20 min wall clock total for all four images. Sizes: soil 1.89 GB, pound 2.01 GB, nginx_proxy 2.28 GB, haproxy 2.7 GB (shared base). |
| Does the REPL/driver work in a container? | **Yes**, with one required flag — see §11.2. `targets.py` enumerated `haproxy 172.23.0.2:80`, `nginx_proxy 172.23.0.3:80`, `pound 172.23.0.4:80` by bridge IP from inside the network. |
| Does an external transducer work? | **Yes.** `external-services.yml` with `address: host.docker.internal, port: 8080` put AlterneraProxy in `TRANSDUCER_DICT` alongside the built ones and round-tripped on the first try. Nothing in `tools/` needed patching. |
| Is the measurement what §4 assumed? | **Yes.** Site `a` → fixed upstream `127.0.0.1:56062` (echo in a container, published on loopback). The echo returns the raw received bytes as the body, so `GET / HTTP/1.1\r\nHost: a\r\n\r\n` came back as our emitted `GET / HTTP/1.1 / Host: a / X-Forwarded-For: 127.0.0.1 / X-Forwarded-Proto: http / X-Forwarded-Host: a`. |
| `python:3.13-slim` for `garden-tools`? | **Yes** — 226 MB, `docker` 7.2.0 + `pyyaml` + `tqdm`, no compiler. Confirms pyproject's `requires-python >=3.13` over the README's stale "3.12+". |
| Can quirks be probed for *transducers*? | **Yes** — `probe_quirks`'s helpers are generic over `Server`; only its CLI is origin-only, as §2 predicted. Real output in §11.4. |
| Blast radius (§7)? | **Nothing.** 13 corpus cases + ~60 quirk probes + canaries produced **zero** `logs/error.log` entries (newest entry in the file predates the spike by 29 minutes) and no crash. All four transducers passed the post-corpus canary — **no pooled-upstream poisoning** from any payload, including the chunk-error ones. |

### 11.2 What the spike CHANGES in the plan

**(a) The driver container needs `--label com.docker.compose.service=<name>`.**
`_make_container_dict` does `{c.labels["com.docker.compose.service"]: c for c
in ...network.containers}` over *every* container on the network — including
the driver itself, which has no such label, so it dies with `KeyError:
'com.docker.compose.service'` before a single payload is sent. One flag fixes
it (the fake service name matches nothing in either yml and is ignored). This
is the only change any part of the garden needed.

**(b) The §2 verdict rule has a hole, and it is exactly the kind the handoff
warned about.** `Transducer.parsed_roundtrip` returns `[]` in two completely
different situations: the transducer **refused** (its 4xx response does not
parse as a request stream) and the transducer **forwarded bytes the garden's
parser cannot read as HTTP**. `categorize_discrepancy([], [])` iterates
`zip_longest` over two empty lists, never enters the loop, and returns
**`OK`**. Verified directly:

```
alternera_proxy:  raw = b'POST / HTTP/1.1\r\nHost: a\r\n...\r\n\r\n+5\r\nhello\r\n0\r\n\r\n'
                 parsed = 0 request(s), leftovers=146B
haproxy:         raw = b'HTTP/1.1 400 Bad request\r\n...'
                 parsed = 0 request(s), leftovers=207B
categorize(us, haproxy) = OK
```

So **"we forwarded a signed chunk-size verbatim" and "haproxy correctly
rejected it" scored as agreement.** Two of the plan's own predicted High-risk
reds (`ours/signed-chunk-size`, `ours/ws-chunk-size`) came out green under the
rule as written in §2. Required amendment, implemented and re-verified in the
spike driver:

1. Classify each transducer's result from its **RAW emitted bytes**, not from
   the parsed list: `REFUSED` (raw starts with `HTTP/`), `FORWARDED`
   (≥ 1 request parsed), `UNPARSEABLE` (bytes emitted, zero requests
   parsed), `SILENT` (nothing).
2. New red tag **`[unparseable]`**: we emitted bytes onto the upstream leg
   that the garden's reference parser cannot read as an HTTP request stream,
   and no reference did the same. This is the strongest signal the suite
   produces — it means the upstream is being handed something no
   standards-compliant parser will agree with us about.
3. Group for the largest-cluster rule **by outcome kind first**: all
   `REFUSED` servers share one group, each `UNPARSEABLE` server groups by its
   emitted bytes, `FORWARDED` servers are partitioned with the garden's own
   quirk-normalised `categorize_discrepancy`. Without this an `UNPARSEABLE`
   server silently joins the `REFUSED` cluster.
4. Two advisory tags on passes, recorded in `detail` and not red:
   `[tied]` (our cluster ties for largest) and `[lenient]` (we forwarded
   while at least one reference refused, but we are still in a largest
   cluster).

The plan's core intuition survived: **largest-cluster is the right primary
rule.** An intermediate "any reference disagrees ⇒ red" formulation was tried
and rejected in the spike — it turned `trophy/14`, `trophy/23` and
`ours/space-before-colon` red, all three being cases where we refuse *with*
the strict references while a lenient one forwards. Siding with haproxy must
never be a red.

**(c) `probe_quirks` helpers raise rather than degrade.**
`get_added_headers` does `raise ValueError(f"Unexpected number of responses
from {server.name}: {len(pts)}")` and pound answers **nothing** to its
`DELETE / HTTP/1.1` probe, which aborted the whole run. The driver must wrap
every probe per-server and fall back to "unknown", logging the degradation —
one unresponsive reference must not cost the run.

**(d) Corpus authoring rule, now explicit.** Trophy payloads carry arbitrary
`Host:` values (`akamai.my-domain.cool`, `whatever`). Since our site is
`a`, the corpus must carry `Host: a` **as authored bytes** — never via
`adjust_host_header`, which regex-replaces the whole line and would destroy
the deliberately-malformed-Host trophies. Trophies whose payload *is* a
malformed Host (`trophy/12`, NUL in Host) keep their bytes and are expected
to 421 on our side.

### 11.3 The 13-case spike matrix (final rule)

```
case                       us           haproxy      nginx        pound         verdict
trophy/01-cl-0x10          REFUSED      REFUSED      REFUSED      REFUSED       pass
trophy/03-cr-chunk-ext     FORWARDED    REFUSED      REFUSED      REFUSED       FAIL [alone]
trophy/09-comma-chunked    FORWARDED    REFUSED      REFUSED      FORWARDED     FAIL [alone]
trophy/10-cr-in-value      FORWARDED    REFUSED      REFUSED      REFUSED       FAIL [invalid]
trophy/14-colon-less       REFUSED      REFUSED      FORWARDED    FORWARDED     pass
trophy/22-cl-cl            REFUSED      REFUSED      REFUSED      REFUSED       pass
trophy/23-cl-and-te        REFUSED      FORWARDED    REFUSED      REFUSED       pass
trophy/25-te-te            FORWARDED    REFUSED      REFUSED      REFUSED       FAIL [alone]
ours/signed-chunk-size     UNPARSEABLE  REFUSED      REFUSED      REFUSED       FAIL [unparseable]
ours/ws-chunk-size         UNPARSEABLE  REFUSED      REFUSED      REFUSED       FAIL [unparseable]
ours/obs-fold              UNPARSEABLE  FORWARDED    REFUSED      FORWARDED     FAIL [unparseable]
ours/space-before-colon    REFUSED      REFUSED      REFUSED      FORWARDED     pass
probe/connection-header    FORWARDED    FORWARDED    FORWARDED    FORWARDED     pass
                                                                  6/13 pass, 7 fail
```

Every §8 prediction that this subset covers was **confirmed**, including the
two-parser seam: `trophy/14` (colon-less) and `ours/space-before-colon` are
refused by the ingress on `:8080` and green here, while nginx and pound
forward them — which is precisely the §4 argument for the forward-port suite,
where the lenient forwarder is the only parser. `trophy/03`'s emitted bytes
show us forwarding the full smuggling payload including the embedded
`GET /bad_path/pwned` while all three references refuse it.

Failing-set density (7/13 on a corpus deliberately weighted toward known
proxy bugs) is consistent with §8's "~8 red of ~50" for the full corpus,
which is a mix of trophies and benign probes.

### 11.4 Probed quirks — the machine-written description of our leniency

```
alternera_proxy  added=[X-Forwarded-Proto, X-Forwarded-Host, X-Forwarded-For]
                removed=[X-Forwarded-Host, X-Forwarded-For]   trashed=[]
                joins_dup=False   allows_missing_host=False
haproxy         added=[]  removed=[connection]  trashed=[]
                joins_dup=False   allows_missing_host=True
nginx_proxy     added=[]  removed=[connection]  trashed=[Host]
                joins_dup=False   allows_missing_host=False
pound           added=[]  removed=[X-Forwarded-For]  trashed=[]
                joins_dup=False   allows_missing_host=True
```

Our `removed` entries are the X-Forwarded-* trio because we *chain/replace*
them (the probe's supplied value does not survive), and `allows_missing_host
= False` is our `421`. `nginx_proxy`'s `trashed=[Host]` is its
`proxy_pass`-upstream config, not a finding. This table is `observations.quirks`
in the report, and §2's claim that it is "the first thing to read after the
matrix" is now demonstrated by finding 11.5(c), which is invisible in the
matrix.

### 11.5 Three findings, none of them fatal, all new

**(a) `[unparseable]` upstream output — the strongest class.** We forward
chunk-size lines that no reference parser accepts (`+5`, `           0`,
`2\r\r;a`) verbatim onto the upstream leg after 200-ing the head. Confirms
§8.3's prediction and localises the fix to `H1ChunkedDecoder.parse_chunk_size/1`
(`Integer.parse(String.trim(hex_part), 16)` accepts a leading sign and eats
surrounding whitespace, where RFC 9112 §7.1 is `1*HEXDIG`).

**(b) `Transfer-Encoding: ,chunked` and doubled `Transfer-Encoding` are
forwarded verbatim** while haproxy 400s and nginx 501s — `trophy/09` and
`trophy/25`, the garden's High/Medium-risk classes. `chunked_final_te?/1`
takes the last comma-token, which reads `,chunked` as chunked; the header
then goes to the upstream unchanged, so a hop that disagrees frames the body
differently. Localised to `H1PoolForwarder.chunked_final_te?/1` plus the
verbatim send.

**(c) We forward the client's `Connection` header untouched — and this is
invisible in the case matrix.** Both haproxy and nginx probe as
`removed=[connection]`; we do not. Measured directly with
`Connection: keep-alive, X-Hop`:

```
through us:       Connection: keep-alive, X-Hop   X-Hop: secret   Keep-Alive: timeout=5
through haproxy:  connection: X-Hop               x-hop: secret   keep-alive: timeout=5
```

haproxy strips the standard tokens from `Connection` (and the header entirely
when only those remain); neither proxy strips the connection-*named* hop
header. The case `probe/connection-header` is **green** because the quirk
normalisation absorbs the difference — exactly the Autobahn lesson, landing
on this suite: the finding lives in `observations.quirks`, not the matrix.
Open question this raises, NOT measured here and worth its own look: a
client's `Connection: close` reaching a **pooled** upstream connection asks
the origin to close a socket `H1ConnectionPool` intends to reuse.

### 11.6 Cleanup and what was left behind

Torn down: the `garden-spike` reverse site (deleted, tenant back to 0 sites),
`reverse_proxy_enabled` restored to `false` on the System Test tenant (read
before the run, verified after), all four containers and the compose network
removed.

**Left in place deliberately**: the five images (`http-garden-soil`,
`-haproxy`, `-nginx_proxy`, `-pound`, `garden-tools`, ~9 GB total) so the
implementing session does not repeat a 20-minute from-source build. Docker VM
free space is now **13.1 GB of 94 GB**; there is ~21 GB of reclaimable build
cache from other projects if it gets tight (`docker builder prune` — not run,
it is not this project's cache to discard).

### 11.7 Revised build order

§9 steps 2–7 stand, with step 1 now done and these deltas folded in:
the `[unparseable]` tag and outcome-aware grouping into `HttpGardenReport`
(step 4) with the `+5` case as a unit-test fixture; the
`--label com.docker.compose.service` flag and per-probe degradation into
the driver (steps 3 and 5); the Host-authoring rule into the corpus
(step 2). The spike's `spike_driver2.py` is a working reference for
steps 3–4.


---

## 12. As built, 2026-08-22

The suite is implemented and has a live baseline. Read
[CONFORMANCE_TESTING.md](CONFORMANCE_TESTING.md) for how to run and read it;
this section is only where the build differed from the plan.

### What shipped

| piece | file |
|---|---|
| corpus (53 cases) | `lib/alternera_proxy/conformance/http_garden_corpus.ex` |
| verdict | `lib/alternera_proxy/conformance/http_garden_report.ex` |
| orchestration | `lib/alternera_proxy/conformance/http_garden_runner.ex` |
| driver | `conformance/http_garden/driver.py` + `Dockerfile` |
| one-time prepare | `conformance/http_garden_prepare.sh` |
| suite script | `conformance/suites/http-garden-reverse.exs` |
| tests (77) | `test/alternera_proxy/conformance/http_garden_{corpus,report,runner}_test.exs` |

Registry entry, `run_conformance.sh` case and a `.gitignore` for
`conformance/vendor/` as planned. The Observatory picks the suite up from
the registry with no UI change, as §6 predicted.

### Renamed after the fact

The suite shipped as `http-garden` and was renamed **`http-garden-reverse`**
the same day, once the forward-port sibling was planned
([HTTP_GARDEN_FORWARD_PLAN.md](HTTP_GARDEN_FORWARD_PLAN.md)). Reason:
every other multi-target tool qualifies both suites
(`testssl-ingress`/`testssl-reverse`, `autobahn-server`/`autobahn-client`),
and a bare `http-garden` beside `http-garden-forward` says nothing about
which listener it measures.

The suite id is the run-to-run diff key (`TestWorker.conformance_history/2`
filters `protocol == ^suite`), so the rename orphaned the existing history —
one Observatory run. That cost only grows, which is why it was done
immediately rather than later. **The compose project, the docker network
(`http-garden_default`), the image prefix and the vendored checkout path are
all still `http-garden`** — they name the upstream tool, not our suite.

### Where the build differed from §0–§10

**(a) `[alone]` split by direction — a change the first baseline forced.**
The plan had one `[alone]` tag. The live run made it obvious that two very
different findings were sharing it: `trophy/03` (we forward a smuggling
payload all three references refuse) and `trophy/16` (we refuse a bare-LF
head all three references accept). Now `[alone-lenient]`, `[alone-strict]`
and plain `[alone]`. The lenient direction is the security finding; the
strict direction is interop and may well be correct as-is.

**(b) `external-services.yml` must be pure ASCII.** `targets.py` opens it
with `encoding="latin1"`, so the em dash in the generated file's comment
decoded to `0x80` and PyYAML refused the whole document — killing the run
before the first payload, with a stack trace pointing at yaml internals
rather than at us. Fixed, and frozen by a test that walks the bytes.

**(c) The site is claimed before any container is touched.** Not in the
plan, and it matters: the echo container has a fixed name that a starting
run force-removes (so a crashed run's leftover is replaced deterministically
rather than silently reused). With containers first, a second concurrent run
would have torn the echo out from under a run already in flight. Reverse-site
hostnames are globally unique, so claiming the site first makes the second
run fail immediately and harmlessly instead.

**(d) The driver does ONE round trip per proxy per case.** The first
implementation called `unparsed_roundtrip` for the raw bytes and then
`server.parsed_roundtrip`, which round-trips the payload again internally —
doubling the traffic and, worse, classifying one connection's bytes while
comparing another's. It now parses the bytes it already has.

**(e) No `observations.admission`.** §7 proposed reading
`ConnectionAdmission.stats()` over `:rpc`. Not built: the per-case canary
turned out to be the better instrument (it localises poisoning to the
payload that caused it, which an aggregate cannot), the testssl suite never
built its equivalent either, and the measured blast radius is nil. Parked
rather than dropped.

**(f) The corpus is 53 cases, not "~50", and its shape shifted.** 24
trophies (upstream entry 8 carries no payload), 15 probes, 14 ours. The
`ours/` group grew because §8's predictions each became a case so they
would be falsifiable — `plus-chunk-size` and `minus-chunk-size` are
separate cases for exactly that reason, and both are red.

**(g) Host normalisation became a documented corpus rule** rather than an
implementation detail: trophies carry `Host: a` as *authored bytes*, flagged
`host_normalized`, and the malformed-Host trophy keeps its own. Tests assert
no upstream placeholder authority survives, since one would silently turn a
parser case into a vhost-routing case.

### The §8 predictions, scored

§8 predicted "~8 red of ~50, three of them High-risk classes". The baseline
is **11 red of 53**, and the three named High-risk classes — `,chunked`
forwarded verbatim, `\r` in chunk-ext whitespace, signed chunk sizes — are
all confirmed red. Everything §8.1 predicted would be green *because* the
ingress refuses it (colon-less lines, `Content-Length : n`, tab-prefixed
first header) is green. The misses are worth recording:

  * §8 predicted `ours/obs-fold` red and it is, but as `[unparseable]`
    rather than a cluster miss — the garden's parser cannot read an
    obs-fold continuation at all.
  * §8 did not predict `trophy/16-bare-lf-head` as red. It is
    `[alone-strict]`: we are the only one that refuses it. The plan had it
    in the "accepted by the ingress, refused by the forwarder → pass"
    bucket, which was right about the mechanism and wrong about the
    verdict, because all three references *accept* bare LF.
  * §8 did not predict `ours/version-1-32`. Both parsers accept
    `HTTP/1.32`, as predicted, but nginx *rewrites* it to `HTTP/1.1` and
    haproxy and pound refuse, so we end up alone among the forwarders.

### Open, and deliberately not fixed here

The findings the baseline produced are written up in
**[CONFORMANCE_FINDINGS.md](CONFORMANCE_FINDINGS.md)** — code locations,
suggested fixes, and the cases that verify each. They are NOT part of this
build: fixing them before the suite could see them would have hidden
whether the suite works.

The headline is that **five of the eleven reds are one function**
(`H1ChunkedDecoder.parse_chunk_size/1` — `String.trim/1` eats CR and
`Integer.parse/2` takes a sign), including the High-risk `trophy/03`
smuggling payload. Then `chunked_final_te?/1` (`,chunked` + duplicate TE),
bare CR forwarded in header values, obs-fold forwarded verbatim, and the
`Connection`-header question — the last needing a decision rather than a
patch, because it interacts with pooled upstream connections and with what
a recorded exchange should look like.

Still parked from §10: the forward-port suite (`:8888`, where the lenient
parser is the only parser — the reason four §8.1 cases are green here),
fuzzing mode, more references, origins as a second axis, and an H2 echo.
