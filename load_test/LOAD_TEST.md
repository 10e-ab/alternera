# Load Test Documentation

> **Important: Default Configuration**
>
> These load tests are configured with **default proxy settings** and represent baseline performance. Your production workload may have different characteristics that require tuning.
>
> Key factors that affect performance:
> - **Routing Rules**: Rules are evaluated per-request using ETS-cached data. Compiled mode offers better performance for complex rule sets.
> - **Recording Settings**: Exchange recording, body capture, and rate limits add overhead.
> - **Connection Pools**: HTTP/1.1 pool size and HTTP/2 max connections per host affect throughput.
> - **Mocks/Spies**: Active test configurations add matching overhead per request.
>
> Tuning can both **increase and decrease** performance depending on your specific needs. Adjust the settings in [TUNING.md](TUNING.md) and update scenarios to match your expected traffic patterns.

## Overview

The Alternera load test suite is a comprehensive performance testing framework that tests the proxy's throughput across multiple protocols. It measures both direct connections to mock servers and connections through the proxy to quantify the overhead of request recording, SSL handling, and real-time updates.

## What It Covers

### Protocols Tested

| Protocol | Description | Mock Server | Proxy Mode |
|----------|-------------|-------------|------------|
| HTTP | Plain text HTTP/1.1 | Bandit (Elixir) | Forward proxy |
| HTTPS | HTTP/1.1 over TLS | Bandit with self-signed certs | CONNECT tunnel |
| HTTP/2 | Multiplexed HTTP/2 over TLS | Bandit with ALPN | CONNECT tunnel + HTTP/2 |
| WebSocket | WebSocket over TCP | Bandit with WebSock | CONNECT tunnel + WS upgrade |

### Test Scenarios

Each protocol has 5 load scenarios with increasing intensity:

| # | Scenario | Purpose |
|---|----------|---------|
| 1 | Light load | Baseline performance |
| 2 | Medium load | Normal traffic |
| 3 | Heavy load | High traffic |
| 4 | Peak load | The highest throughput |
| 5 | Overload | Just past it: no more throughput, longer response times |

The connections and requests of each differ per protocol
(`LoadTest.Scenarios` in `load_test.exs`). They are given for a machine with
10 cores. With small payloads the HTTP protocols scale down and up from there,
by (cores / 10) to the power of 1.4, to at most 2,500 connections: Peak and
Overload were set on a 4-core and an 18-core machine, and the load that gives
the highest throughput grows faster than the number of cores. WebSocket with small payloads does not scale.
Passthrough, and every protocol with medium or large payloads, scale down in
proportion to the cores and not up. The connections of each:

| Protocols | Machine | Light | Medium | Heavy | Peak | Overload |
|---|---|---|---|---|---|---|
| `http`, `http1_http2` | 4 cores | 11 | 28 | 67 | 152 | 244 |
| | 10 cores | 40 | 100 | 240 | 550 | 880 |
| | 18 cores | 91 | 228 | 547 | 1,252 | 2,004 |
| `https`, `https1_https2` | 4 cores | 11 | 28 | 67 | 139 | 222 |
| | 10 cores | 40 | 100 | 240 | 500 | 800 |
| | 18 cores | 91 | 228 | 547 | 1,139 | 1,822 |
| `http2`, `http2c`, `http2_http1` | 4 cores | 1 | 2 | 6 | 11 | 19 |
| | 10 cores | 3 | 8 | 20 | 40 | 70 |
| | 18 cores | 7 | 18 | 46 | 91 | 159 |
| `https2_https1` | 4 cores | 1 | 2 | 3 | 6 | 11 |
| | 10 cores | 3 | 6 | 12 | 22 | 40 |
| | 18 cores | 7 | 14 | 27 | 50 | 91 |
| `websocket`, `websocket_tls` | any | 4 | 8 | 20 | 160 | 400 |

An HTTP/1.1 connection sends 100 requests, one at a time. An HTTP/2 connection
sends 1,000, 16 at a time: the run holds the proxy's stream limit there, for
the Load Test tenant, and puts it back afterwards. The mock server waits before
it answers, 24 ms on average, so N requests in flight cannot pass N / 0.024
requests per second, however fast the proxy is: when the proxy keeps up with
the direct run and its CPU is low, the scenario is limited by its connections,
not by the proxy. The report's "cores busy" line shows which.

The proxy accepts 1,000 connections from one address
(`ALTERNERA_MAX_CONNECTIONS_PER_IP`), and a load test opens all of its from
one. A run therefore raises that limit to 2,500 on the node under test, for
every address, and the tenant reset at the end puts it back, also after a run
that failed or was stopped. When the limit cannot be raised, because the run has
no Erlang connection to the node, the scenarios stop at 1,000 connections and
the report says so. HTTP/1.1 connections open 250 at a time, because
the kernel queues a limited number until the server accepts them (1,024 on
macOS) and resets the rest.

How to read two of the comparisons with the direct run:

- `http2` and `http2c`: the direct run is not held to 16 requests at a time per
  connection, so it is a heavier load than the proxy run and the overhead
  percentage says little. Compare proxy runs with each other.
- `http2_http1` and `https2_https1`: the direct run is HTTP/1.1 with 16
  connections for each HTTP/2 one, so both have the same requests in flight.
  With `-d` they do not: the delay is per connection, and the direct run has
  16 times as many.

A WebSocket mock echoes at once, so nothing holds the clients back. Every
message is two recorded rows. Up to Peak they fit in the recorder's buffer and
the result is the relay's. Overload does not fit: the proxy holds the senders
while the database catches up, and the result is the database's.

### Longer runs

`-m 10` makes every scenario ten times as long. With small payloads each
connection stays open and keeps sending for the whole run, so nothing gives
the proxy a pause to catch up in, and the report adds the throughput and the
median response time in ten equal parts of the run. A total that hides a
slowdown shows it there. An HTTP/2 connection is given up after 60 seconds
without an answer; what it had not sent yet counts as failed. Large files, and WebSocket with medium or large
messages, still start their workers again for each iteration.

Runs of these protocols from before 2026-12-31 used other scenarios and are not
comparable. Passthrough kept its own.

### Metrics Collected

- **Throughput**: Requests per second (direct vs proxy)
- **Latency**: Response time distribution
- **Connection stats**: Connections opened/reused
- **Error rates**: Success/failure counts
- **Protocol-specific**:
  - HTTP/2: Multiplexing ratios, stream counts
  - WebSocket: Connect time, round-trip time (RTT), messages/sec

## How to Run

### Quick Start (Local Testing)

```bash
# 1. Start the Phoenix server with high file descriptor limits
./scripts/start_server.sh

# 2. Set environment variables
export TEST_API_KEY=your-api-key-here
export LOAD_TEST_TENANT_ID=your-load-test-tenant-id

# 3. In a separate terminal, run load tests
./load_test/run_load_test.sh http      # HTTP/1.1 tests
./load_test/run_load_test.sh https     # HTTPS tests
./load_test/run_load_test.sh http2     # HTTP/2 tests
./load_test/run_load_test.sh websocket # WebSocket tests
```

### Remote Server Testing

```bash
# 1. Configure environment variables
export PROXY_HOST=staging.example.com
export PROXY_PORT=8888
export PHOENIX_HOST=staging.example.com
export PHOENIX_PORT=4000
export TEST_API_KEY=your-api-key-here
export LOAD_TEST_TENANT_ID=your-load-test-tenant-id

# 2. Run load tests against remote server
./load_test/run_load_test.sh http
```

See `env.test.example` in the project root for all configuration options.

### Command Line Options

```bash
# Run specific scenario(s)
./load_test/run_load_test.sh http -s 1        # Light load only
./load_test/run_load_test.sh http -s 3,4,5    # Heavy through overload
./load_test/run_load_test.sh http -s heavy    # By name

# Increase request count
./load_test/run_load_test.sh http -m 2.0      # Twice as long
./load_test/run_load_test.sh http -s 5 -m 3.0 # Overload, three times as long

# Warmup before measuring (uses highest scenario settings)
./load_test/run_load_test.sh http -w 1        # 1 warmup round
./load_test/run_load_test.sh http -s 3 -w 2   # 2 warmup rounds using Heavy load settings

# Replicates: run each scenario N times, report mean ± stddev
./load_test/run_load_test.sh https -s 3 -w 1 -r 3

# Fail the run when the proxy node grows past a bound
./load_test/run_load_test.sh http2 -P large -s 3 --max-binary-growth-mb 256

# Skip server-side metrics collection
./load_test/run_load_test.sh http -n          # No PerformanceMetrics

# List available scenarios
./load_test/run_load_test.sh http -l
```

### Warmup Phase

Use `-w <rounds>` to run warmup rounds before the measured test phase. Each round runs the full scenario (same concurrency, requests, and ports). This is useful for:
- Warming up JIT compilation
- Filling connection pools
- Stabilizing database caches
- Getting more consistent benchmark results

The warmup uses settings from:
- **If a scenario is specified**: Uses the highest (last) scenario from your selection
- **If no scenario is specified**: Uses the Peak scenario settings (at capacity, not overload)

Warmup results are not included in the final metrics.

Warmup requests carry the run's `x-load-test-*` headers with `x-load-test-scenario: warmup`, so Search can find them (**Load Test Scenario** equals `warmup`) or leave them out.

### Replicates: comparing two builds

One run of a scenario is not a measurement. The same scenario against the
same build has moved by more than half between successive runs on a
developer machine, so a single before/after pair reads noise as a result.

`-r <n>` runs every scenario `n` times. Inside each replicate the direct run
and the proxy run alternate, and the socket-cleanup wait runs between
replicates as it does between scenarios. The result table shows the mean, and
under it:

```
   Spread across 3 replicates (mean ± stddev, CV = stddev / mean)
     Successful req/s   direct 387.1 ± 36.9 (CV 9.5%)    proxy 356.8 ± 33.2 (CV 9.3%)
     Median response    direct 21.0ms ± 0.0 (CV 0.0%)    proxy 23.5ms ± 0.7 (CV 3.0%)
     Paired overhead    median +11.9% ± 3.37, throughput +7.83% ± 0.22
```

Read the *paired overhead* first. It is computed per replicate (this
replicate's proxy run against this replicate's direct run) and then averaged,
so drift between replicates cancels instead of landing in the difference. In
the example the raw throughput varies by 9% and the paired overhead by 0.2
points: the second is the number that can show a change. A difference between
two builds counts when it is clearly larger than the spread on both; a
warning is printed when throughput CV passes 15%, which means the machine was
too busy for the run to say much.

To compare builds: warm up (`-w 1`), use three or more replicates, keep the
scenario selection identical, and compare the paired overheads. For
replicates the minimum and maximum are the extremes over all runs, the error
count is the sum, and everything else is the mean. The JSON report keeps the
mean in the fields the Observatory reads and adds `replicate_count`, `spread`
and the per-replicate results beside them.

### Proxy-node sampling: is it bounded?

Throughput and latency say whether the proxy is fast. They do not say whether
it is *bounded*: a fast upstream feeding a slow client completes correctly
whether the proxy held 64 KiB or 600 MiB to do it. Backpressure is judged on
the proxy's own memory, so every proxy phase is sampled (every 250 ms by
default) over distribution, through
`Alternera.Testing.LoadTestProbe.snapshot/1`, and reported under the
result table (figures here are illustrative):

```
   Proxy node (14 samples, baseline 412.0 MB)
     memory peak      655.1 MB total (+243.1), binary 301.7 MB (+266.2), processes 96.0 MB, ets 61.3 MB
     after cleanup    418.4 MB total (+6.4 vs baseline), deepest mailbox 0
     deepest mailbox  4000  (Alternera.Proxy.Streaming.H2ConnectionHolder.init/1)
     largest process  18.2 MB  (Alternera.Proxy.ExchangeBuffer)
     peaks            600 connections, 2412 processes, run queue 9
     recording queue  exchange_buffer 12000 rows
```

* *Growth over baseline* is the figure to read; the absolute total depends on
  what the node already held.
* *After cleanup* is read once the sockets have closed. Growth still there is
  retention, not a peak.
* *Deepest mailbox* names the process: a registered name, an OTP initial call,
  or for a connection handler the innermost frame of the application on its
  stack, which is the codec it is running.
* *Recording queue* is the depth of the recording buffers' ETS tables, the
  same reading `Telemetry.RecordingBufferDepth` warns on.

#### CPU per request: the figure for comparing builds

```
     CPU per request  1147.1 ± 83.6 (CV 7.3%) µs of scheduler work, 18081.3 ± 199.2 (CV 1.1%) reductions  (9.81 cores busy, 15000 requests)
       incl. deferred 1154.6 ± 78.3 (CV 6.8%) µs, 18214.3 ± 21.0 (CV 0.1%) reductions  (through socket cleanup: ...)
```

The probe reports the node's cumulative CPU counters, and the sampler divides
the difference across a proxy phase by the requests it served. **Compare
builds on reductions per request.** A reduction is the VM's own unit of
work: it has no clock in it, so it does not move when the load generator,
the mock server or anything else competes for the machine. Measured on a
developer machine, its run-to-run CV is 0.1 to 2% where throughput's is 10 to
15%, which is the difference between resolving a 2% change with three
replicates and not resolving a 10% one. One such change measured both ways:
throughput 6,765 ± 1,045 against 6,560 ± 446 req/s (nothing to see),
reductions 18,815 ± 55 against 18,411 ± 332 per request (2% less work).

* *µs of scheduler work* is core-microseconds: each scheduler's active share
  of the phase, summed, times its length, per request. A scheduler spinning
  for work is not active. On a **saturated** node this is only throughput
  upside down (busy cores divided by requests per second) and is as noisy as
  throughput; it becomes informative below saturation, where it says how much
  of the machine a request costs. *Cores busy* says which case a run was.
* *Reductions* undercount work done inside NIFs, which is where TLS
  encryption happens, so a change that only moves bytes through `:ssl`
  differently can be invisible here. Process hops, message passing, parsing,
  ETS and map work all show.
* *Reductions* see nothing of pipeline steps that run their work outside the
  VM: WebAssembly steps (JavaScript, Lua, a module) and plugin hosts (Camel,
  Command). A run with such steps prints a `! not counted` line under *CPU
  per request* with their time per request and, when it could be read, the
  CPU of the proxy's child processes; the Observatory marks the run's
  reductions with a `!`. Compare such runs on time as well.
* *Incl. deferred* closes the account at the post-cleanup snapshot, so work
  the proxy put off past the traffic (the recording flush) is charged to the
  requests that caused it. Idle time adds nothing to either figure.
* The sampler's own probe calls are in the total. They are the same in every
  run, so they cancel in a comparison.

Four flags turn the observation into a verdict; exceeding one fails the run
with exit code 1, judged on the worst replicate:

| Flag | Bound |
|------|-------|
| `--max-mem-growth-mb <n>` | Peak total memory growth over the baseline |
| `--max-binary-growth-mb <n>` | The same for the binary allocator, where bodies in flight live |
| `--max-mailbox <n>` | Deepest mailbox of any process on the node |
| `--max-process-mb <n>` | Largest single process, the per-connection bound |

`--sample-interval <ms>` changes the interval and `--no-sampler` turns it off.
The sampler needs distribution, which the shell wrapper always starts, and a
proxy running a build that has the probe module. Against an older build or an
unreachable node it prints one "Proxy sampler off" line and the test runs as
before; a ceiling set on a run that could not be sampled fails, because a
bound nobody measured was not met. Scenarios 7 and 8
(`load_test/scenarios/`) run under the same sampler with a default binary
ceiling of 32 MB.

The sampler also reads what pipelines hold for their body steps: the
held-bytes budget on every sample, and the spool files on disk before the
scenario and after cleanup. The report line reads like this:

```
     held bodies      peak 13.0 MB in 13 claims; after cleanup 0 bytes, 0 claims, 0 spool files left
```

Two more ceilings turn a leak into a failed run:

| Option | What it bounds |
|---|---|
| `--max-held-bytes-settled <n>` | Bytes the held-bytes budget still holds after cleanup (use 0) |
| `--max-spool-files-settled <n>` | Spool files left after cleanup beyond those there before (use 0) |

### Pipeline profiles, doors and modes

These options run the traffic through pipelines installed on the Load Test
tenant for the run:

```bash
# Forward door, a header-rewrite pipeline, compiled mode
./load_test/run_load_test.sh http -s 1 --pipeline-profile headers --mode compiled

# The same through the reverse door (a load-reverse.test site on the first mock port)
./load_test/run_load_test.sh http2 -s 1 --door reverse --pipeline-profile headers

# The baseline for comparison: the same door and protocol, no pipelines
./load_test/run_load_test.sh http2 -s 1 --door reverse --pipeline-profile none
```

| Option | Values |
|---|---|
| `--pipeline-profile <p>` | `none` (default), `headers`, `transform:stream`, `transform:full`, `script:stream`, `script:full`, `script:trivial`, `javascript:trivial`, `javascript:full`, `lua54:trivial`, `lua54:full`, `wasm:full`, each guest profile also with `@wasmex` (`javascript:full@wasmex`, ...), `branching`, `request_step`, `secrets`, `secrets:body`, `large_body:request`, `upstream`, `response_cache`, `json_index:auto`, `json_index:off`, `json_index:always`, `json_write:auto`, `json_write:off`, `validate:split`, `validate:whole`, `script_json:decode`, `script_json:json` |
| `--door <d>` | `forward` (default) or `reverse`. The reverse door takes `http`, `https` and `http2` only |
| `--mode <m>` | `interpreted` (default) or `compiled`; `none` is always interpreted |
| `--large-table <t>` | `shared` (default) or `stress`: the table a pipeline run takes at `-P large` (below) |

With any of the three, the report label, and with it the JSON file name and
the Observatory's protocol, is `pl-<profile>-<door>-<mode>-<protocol>`, for
example `pl-transform_full-reverse-compiled-http2`; the report also carries
`door`, `pipeline_profile`, `mode` and `compiled_version`. The profile is
installed over RPC before the scenarios (the run aborts if that fails) and
disabled (not deleted, so the run's pipeline executions still name
them) by the tenant reset at the end; the next install deletes them. The wrapper also resets the
tenant in an `EXIT` trap, so a failed or interrupted run leaves no profile behind.
Use `-M get,post` so the body profiles have request bodies to work on.

Every body the clients send and the mock answers is a JSON array, at every
size: GETs answer with records, a POST, PUT or PATCH sends records and gets
back one element saying what the mock received (`records`, `marks`, the
`first` element; for an upload `bytes` and `sha256` too), and a DELETE gets
one element. That echo is how a run sees what a request-side step did.
`-P large` is a JSON array of exactly N MiB of 1 KiB records.

The body profiles rewrite that array on both sides, and each gives the same
body: `transform:*` and `script:*` in pairs, one streamed and one held, and
`javascript:full`, `lua54:full` and `wasm:full` held like `script:full`,
so the four compare the steps that run code. A GET or DELETE has no request
body, so their request step is skipped there.

A profile is laid out like a real tenant's pipelines: one pipeline per
route (`/fast`, `/json`, `/list`, `/medium`, `/small`, `/payload`,
`/upload`) on the exact host the run's traffic names (`localhost`, or the
reverse site's host at the reverse door), with the route as a path
condition. Every profile but `none` also adds 24 active neighbours that
are tried first and never match: 12 on the same host under
`/api/v1/<resource>`, 12 on `svc-<n>.example.com`.

| Profile | What it does |
|---|---|
| `headers` | Sets two request headers and one response header |
| `transform:stream` | Prepend `[{"lt":"req"},` and Append `]` (`"res"` on the response): the array is wrapped and streams |
| `transform:full` | The same body by two anchored Regex replaces, which hold it; no body limit |
| `script:stream` | A Script with `each` sets `"lt": "req"` (`"res"`) on every record; streams |
| `script:full` | The same by `json.decode` of the whole body and `json.encode`; holds, no body limit |
| `javascript:full` | The same in a JavaScript step by `JSON.parse` and `JSON.stringify`; holds, no body limit, a Body × memory limit |
| `lua54:full` | The same in a Lua 5.4 step by `json.decode` and `json.encode`; holds, no body limit, a Body × memory limit |
| `script:trivial`, `javascript:trivial`, `lua54:trivial` | One step per side that returns `1` into a variable, on the head: what a step's call costs with no body |
| `<guest profile>@wasmex` | The JavaScript, Lua 5.4 and WebAssembly module profiles on wasmex inside the node instead of the default port runtime (pooled OS processes of the framework's host program, which the plain names need: the images carry it, `mix alternera.wasm_host` builds it); pipelines named `... wasmex` |
| `wasm:full` | The same in a WebAssembly module step running `json_transform.wasm`, a Rust module (`alternera_plugin_wasm_module/guest/json-transform` in [alternera-wasm](https://github.com/10e-ab/alternera-wasm)) configured with `{"set": {"lt": "MARK"}}`; holds, no body limit, a Body × memory limit. The install stores the module for the tenant as one of its admins |
| `branching` | A three-way choice on a header and a Fail inside a try that fires on about 1 request in 10 |
| `request_step` | A Request step to the first mock's `/health`, then a Respond step with its status: the request itself never goes upstream |
| `secrets` | The secret `LOADTEST_KEY` into a request header and a query parameter |
| `secrets:body` | The secret `LOADTEST_KEY` into the request body and the response body: Prepend `[{"lk":"{{secret.LOADTEST_KEY}}"},` and Append `]` on both sides, streamed. The mock gets the value; the client gets the reference. Use `-M get,post` |
| `large_body:request` | A Request step sends each held upload on to the mock |
| `upstream` | An Implementation of one Upstream step and nothing else: the control for `response_cache` |
| `response_cache` | The same Upstream inside a cache container (default key, 300 s): after the first request to a URL, a GET is answered from the cache and the mock is not called |
| `json_index:auto` | Four Set steps per side each read one record's `id` from the body (records 0, 50, 99, 1000) into a variable; the first read builds the body's JSON index and the other three read through it |
| `json_index:off` | The same with the pipeline's `request_body_index` and `response_body_index` set to `off`: every Set step scans the body again |
| `json_index:always` | The same with both set to `always`: the index is built before the first Set step |
| `json_write:auto` | `json_index:auto` with one more Set step first on each side, writing `"lt"` and `"lu"` into record 0 of the body; the four reads go through the edited document |
| `json_write:off` | `json_index:off` with the same write first: the write and every read scan the body |
| `validate:split` | a Validate JSON step on each side (`on_invalid: continue`) whose schema (`items` of objects with an integer `id`) is checked one record at a time through the body's document |
| `validate:whole` | the same schema with `not: {type: null}` beside it, which does not split: the body is decoded whole for the check |
| `script_json:decode` | a Script on each side sets `"lt"` on the body's first record by `json.decode` of the body, the change and `json.encode`: the body is read whole and encoded again |
| `script_json:json` | the same change on `res.json` (`req.json`) and `return res.json`: the body is read through its JSON document, over its file when spooled, and only the changed record is written |

With `-P large`, every pipeline run takes one shared table, whatever its
profile and `none` included, so two profiles' rows carry the same bodies
at the same concurrency and compare row for row. It stops at 8 MB because
a guest gets at most 128 MiB of memory a call and the JavaScript engine
holds about ten times the body:

| Scenario | Every profile (`--large-table shared`, the default) |
|---|---|
| 1 Light load | 1 MB, c=16 |
| 2 Medium load | 4 MB, c=16 |
| 3 Heavy load | 8 MB, c=16 |
| 4 Peak load | 4 MB, c=32 |
| 5 Overload | 8 MB, c=32 |

A run with no pipeline axes keeps the protocol's own large table. Large
pipeline runs before 22 November 2026 took each profile's own table (the
stress tables below, or the protocol's), so their rows do not compare with
later ones; the Observatory records the table a run took in its config
(`large_table`), and its `pipeline-large` preset runs the stress tables.
Every
profile pipeline has the same 120 s budget and gives each of its steps
60 s, so under load no profile times out where another is only slow.

A GET
downloads; a POST or PUT uploads the same array to the mock's `/upload`,
streamed, hashed and counted on both ends. When a body profile rewrites
the body the client checks its marks instead of its hash: one
`"lt":"res"` in a download for a Transform profile, one per record for a
Script, JavaScript or WebAssembly module profile, and in an upload's answer the mock's count of
`"lt":"req"` the same way.

`--large-table stress` gives each body profile a table of its own instead,
under the same five scenario names, for the audit's L cases: bigger bodies
where the profile can take them. Their rows compare only within a profile;
a profile without one runs the protocol's large table, and the report label
gains `-stress`.

| Scenario | `transform:full`, `script:full` | `transform:stream`, `script:stream` | `large_body:request` | `javascript:full`, `lua54:full`, `wasm:full` (and `@wasmex`) |
|---|---|---|---|---|
| 1 Light load | 2 MB, c=16 | 10 MB, c=8 | 2 MB, c=4 | 1 MB, c=16 |
| 2 Medium load | 10 MB, c=16 | 50 MB, c=8 | 10 MB, c=4 | 4 MB, c=16 |
| 3 Heavy load | 50 MB, c=16 | 100 MB, c=8 | 10 MB, c=16 | 8 MB, c=16 |
| 4 Peak load | 10 MB, c=64 | 100 MB, c=16 | 10 MB, c=32 | 4 MB, c=32 |
| 5 Overload | 50 MB, c=64 | 100 MB, c=32 | 50 MB, c=16 | 8 MB, c=32 |

`javascript:full`, `lua54:full` and `wasm:full` (and their `@wasmex`
variants) take the shared table here too. These
are the audit's L cases:

```bash
# L-1: hold and spool, the whole table (use -s to pick rows)
./load_test/run_load_test.sh http -P large -M get,post --large-table stress --pipeline-profile transform:full \
  --max-held-bytes-settled 0 --max-spool-files-settled 0
# L-2: streaming, up to 100 MB
./load_test/run_load_test.sh http -P large -s 3 -M get,post --large-table stress --pipeline-profile script:stream
# L-3: the held-bytes budget cut to 32 MiB for the run (put back afterwards)
./load_test/run_load_test.sh http -P large -s 4 -M get,post --large-table stress --pipeline-profile transform:full --held-budget-mb 32
# L-4: half the uploads abandoned halfway
./load_test/run_load_test.sh http -P large -s 3 -M post --large-table stress --pipeline-profile transform:full --abort-ratio 0.5 \
  --max-held-bytes-settled 0 --max-spool-files-settled 0
# L-5: slow readers on rewritten HTTP/2 responses
./load_test/run_load_test.sh http2 -P large -s 3 -M get --large-table stress --pipeline-profile transform:full --slow-reader-ms 5
# L-7: a Request step sending each held upload on
./load_test/run_load_test.sh http -P large -s 3 -M post --large-table stress --pipeline-profile large_body:request
```

### The JSON index

The three `json_index:` profiles run the same steps and differ only in the
body's JSON index, so the cost of parsing a body once per exchange against
once per step is the gap between `json_index:auto` and `json_index:off`, and
the gap to `none` is the four reads. Only bodies of 64 KiB or more go
through the index: `-P medium` puts `/medium` (about 73 KB) just past it,
and every `-P large` payload is far past it and spooled (no body limit).
Smaller bodies are decoded whole by every step under all three, so
`-P small` shows no difference. Use `-M get,post` for request bodies too.
The Observatory preset `json-index` runs all four over `http` and `http2`
at `medium` and `large`.

```bash
./load_test/run_load_test.sh http -P medium -M get,post --pipeline-profile json_index:auto
./load_test/run_load_test.sh http -P medium -M get,post --pipeline-profile json_index:off
./load_test/run_load_test.sh http -P large -s 2 -M get,post --pipeline-profile json_index:always
```

With `-P large` they take the shared table; with `--large-table stress`
one of their own: 1 MiB at c=8, 10 MiB at c=8 and c=16, 50 MiB at c=4 and
c=16. A Set step is not handed the body as a file, so each
step that runs holds the whole body.

L-6 (a Map soak) needs the Map plugin, which is experimental and not
installed outside the test suite.

### Direct Script Usage

```bash
# Using the Elixir script directly
elixir load_test/load_test.exs --protocol http
elixir load_test/load_test.exs --protocol https --scenario 1,2,3
elixir load_test/load_test.exs --protocol http2 --multiplier 2.0
```

## Setup Requirements

### Local Testing Setup

#### Automated Setup (Recommended)

Run the setup script to configure everything:

```bash
./load_test/setup_load_test.sh
```

This script:
1. Creates the loopback alias for 127.0.0.4 (requires sudo)
2. Creates the "Load Test" tenant via RPC
3. Creates the "Load Test User" client
4. Configures IP-based authentication for 127.0.0.4

#### Manual Setup Steps

If the automated setup doesn't work or you need manual control:

#### 1. Network: Loopback Alias

The load test uses IP 127.0.0.4 to isolate test traffic from development traffic.

**macOS:**
```bash
sudo ifconfig lo0 alias 127.0.0.4 up
```

**Linux:**
```bash
sudo ip addr add 127.0.0.4/32 dev lo
```

**Verify:**
```bash
ping -c 1 127.0.0.4
```

**Note:** This alias is not persistent and must be recreated after each system reboot.

#### 2. File Descriptor Limits

macOS defaults to only 256 file descriptors per process. Load testing requires 65,536+.

**Temporary (current shell):**
```bash
ulimit -n 65536
```

**Before starting Phoenix:**
```bash
ulimit -n 65536
mix phx.server
```

**Or use the start script:**
```bash
./scripts/start_server.sh
```

**Permanent (macOS):**

Create `/Library/LaunchDaemons/limit.maxfiles.plist`:
```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
  <dict>
    <key>Label</key>
    <string>limit.maxfiles</string>
    <key>ProgramArguments</key>
    <array>
      <string>launchctl</string>
      <string>limit</string>
      <string>maxfiles</string>
      <string>65536</string>
      <string>200000</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
  </dict>
</plist>
```

Then load it:
```bash
sudo launchctl load -w /Library/LaunchDaemons/limit.maxfiles.plist
```

#### 3. Tenant Configuration (via RPC)

If the Phoenix server is running with distributed Erlang:

```bash
# Start server with distributed node name (the script keeps the
# distribution port on loopback; the cookie is public)
./scripts/start_server.sh iex

# Setup tenant via RPC
elixir --name setup@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" -e '
  Node.connect(:"alternera@127.0.0.1")
  :rpc.call(:"alternera@127.0.0.1", Alternera.Testing.LoadTestSetup, :ensure_setup, [])
'
```

#### 4. Tenant Configuration (via UI)

Alternatively, create the tenant manually:

1. Go to http://localhost:4000/admin/tenants
2. Create tenant named "Load Test"
3. Create a client named "Load Test User" with IP auth mode
4. Add IP address 127.0.0.4 to the client

### Remote Testing Setup

#### 1. API Key

Create an API key in the Phoenix UI:
1. Log in to http://your-server:4000
2. Go to Settings > API Keys
3. Create a new API key with appropriate permissions
4. Save the key value for the `TEST_API_KEY` environment variable

#### 2. Load Test Tenant

Find or create the Load Test tenant:
1. Go to http://your-server:4000/admin/tenants
2. Find or create a tenant for load testing
3. Copy the UUID for the `LOAD_TEST_TENANT_ID` environment variable

#### 3. Environment Variables

Required environment variables for remote testing:

| Variable | Description | Example |
|----------|-------------|---------|
| `PROXY_HOST` | Proxy server hostname/IP | `staging.example.com` |
| `PROXY_PORT` | Proxy server port | `8888` |
| `PHOENIX_HOST` | Phoenix web server hostname/IP | `staging.example.com` |
| `PHOENIX_PORT` | Phoenix web server port | `4000` |
| `TEST_API_KEY` | API key for configuration | `your-api-key-here` |
| `LOAD_TEST_TENANT_ID` | Load test tenant UUID | `uuid-here` |

Create a `.env.test` file or export directly:

```bash
# Copy example file
cp env.test.example .env.test

# Edit with your values
nano .env.test

# Source it
source .env.test
```

## Test Reports

Test output is automatically saved to timestamped report files in `load_test/reports/`:

```
load_test/reports/
├── http_s1_20260118_092531.log      # HTTP scenario 1
├── http2_s2_20260118_092531.log     # HTTP/2 scenario 2
├── websocket_s3_20260118_093000.log # WebSocket scenario 3
└── ...
```

Report filenames include:
- Protocol (http, https, http2, websocket)
- Scenario number (s1, s2, etc.)
- Timestamp (YYYYMMDD_HHMMSS)

Reports include full test output, metrics, comparison tables, and any errors encountered.

## Architecture

### Components

```
load_test/
├── run_load_test.sh          # Main entry point (bash wrapper)
├── setup_load_test.sh        # One-time setup script
├── load_test.exs             # Main Elixir test runner
├── LOAD_TEST.md              # This documentation
├── TUNING.md                 # Performance tuning guide
├── reports/                  # Test output reports (timestamped)
└── support/
    ├── setup.exs             # IP/tenant configuration helpers
    ├── common.exs            # Shared utilities and display functions
    ├── mock_server.exs       # Bandit-based mock HTTP servers
    ├── websocket_mock_server.exs # Bandit-based WebSocket echo servers
    ├── connection_tracker.exs # Connection/stream tracking
    ├── http1_client.exs      # HTTP/1.1 client (Mint-based)
    ├── http2_client.exs      # HTTP/2 client (Mint-based)
    └── websocket_client.exs  # WebSocket client (raw TCP with frame encoding)
```

### Flow

1. **Setup Phase**
   - Enable PerformanceMetrics telemetry on running Phoenix server
   - Configure Load Test tenant for the target protocol
   - Start embedded mock servers (auto-cleanup on exit)

2. **Test Phase**
   - For each scenario:
     - Run direct tests (client → mock server)
     - Run proxy tests (client → proxy → mock server)
     - Collect metrics

3. **Report Phase**
   - Display comparison tables
   - Show connection/multiplexing stats
   - Print PerformanceMetrics summary from server

### IP Allocation

| IP Address | Purpose |
|------------|---------|
| 127.0.0.1 | Default/production development |
| 127.0.0.2 | Legacy integration tests |
| 127.0.0.3 | System test tenant |
| 127.0.0.4 | **Load test tenant** |
| 127.0.0.5 | System test tenant 2 |

### Mock Server Ports

| Protocol | Default Base Port | Count |
|----------|-------------------|-------|
| HTTP | 9999 | 100 ports (9999-10098) |
| HTTPS | 9443 | 100 ports (9443-9542) |
| HTTP/2 | 9443 | 100 ports (9443-9542) |
| WebSocket | 19800 | 100 ports (19800-19899) |

## Troubleshooting

### "Too many open files" (emfile)

The server was started without sufficient file descriptor limits.

```bash
# Restart with high limits
./scripts/start_server.sh
```

### "Load test IP not configured"

The loopback alias is missing.

```bash
# macOS
sudo ifconfig lo0 alias 127.0.0.4 up

# Linux
sudo ip addr add 127.0.0.4/32 dev lo
```

### "Proxy server not running"

The Phoenix server isn't running on port 8888.

```bash
./scripts/start_server.sh
# or, with a shell
./scripts/start_server.sh iex
```

### "Could not connect to Phoenix server"

The server wasn't started with distributed Erlang.

```bash
# Use the start script. It names the node and keeps the distribution
# port on loopback: the cookie is public, so do not start the node by hand
# without `--erl "-kernel inet_dist_use_interface {127,0,0,1}"`.
./scripts/start_server.sh iex
```

### Viewing Load Test Traffic

To see load test traffic in the monitor UI:
1. Go to http://localhost:4000/admin/tenants
2. Add yourself as a member of the "Load Test" tenant
3. Switch to "Load Test" context in the UI

## Related Documentation

- [TUNING.md](TUNING.md) - Performance tuning, configuration parameters, and monitoring
- `docs/internals/chapters/observability.adoc` - High-frequency message handling
