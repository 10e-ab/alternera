# Recording loss policy

Recordings are never dropped under load. If recording cannot keep up, the
answer is backpressure that slows traffic, for every protocol, never a cap
that sheds rows. A loss path that backpressure cannot prevent, such as a
failed insert or a crash, is a bug: retry until durable, be loud, never
delete silently. The proxy makes no exception for a database outage: a
dead Postgres is handled the same way as a slow one, traffic stalls until
it returns, and nothing is dropped anywhere for any reason. A tenant may
make that exception for itself (2026-11-02, below): its
`database_outage_policy` can pass traffic unrecorded, or refuse it,
while the database is away and a buffer is at its mark, and what that
sheds is counted and reported, never silent.

This file is the decision record behind that policy. The mechanism as it
runs today is described in the recording chapter of the internals guide
(`docs/internals/`); code and tests cite this file by the section labels
below (L1.1 to L1.6, L2, L3, L4, "measure-first", "audit") for the
reasoning behind specific choices. The file name is historical: the policy
began as a rethink of WebSocket recording after a load test lost about a
million message rows, and the labels have been stable since.

## Root cause

The lost rows were not a database-drain problem. Batched inserts already
existed. The bottleneck was the singleton `WebSocketRecorder` process, in
which every message's payload work ran serially: rate-limit check, masking,
full-binary printable scans, preview generation, storage-tier decision, file
I/O and a stats update. Around 26 to 31 thousand messages a second that
process saturated a core, its mailbox passed a thousand entries, and the
front door started shedding. Batching harder would have changed nothing.
The structural fix is L3 below.

## Constraints any change must keep

- No unbounded mailbox or queue growth: the pre-rework recorder would have
  taken the node down under today's load, killing relay and recording for
  every tenant. A blocked producer is the bound; queues are capped by a
  watermark, not by shedding.
- Relay latency is coupled to recording throughput by design. When
  recording saturates, traffic slows.
- No Postgres-outage exception in the proxy, see above; a tenant's own
  `database_outage_policy` is the one place traffic and recording part,
  by that tenant's choice, and it counts what it sheds.
- Failure recordings always record (`ctx.failure?` bypasses the
  tenant-configured gates).
- A recording error must never corrupt forwarding. Blocking is acceptable;
  crashing the relay is not.

## L1. Silent-loss bugs

Every path that could lose a row or a body without saying so. All six are
fixed; the numbers are the labels the code uses.

- **L1.1 Untracked sessions.** Message recording no longer depends on the
  recorder's in-memory session map. The session context rides every
  `record_message` from `WebSocketUpgrade` through the frame recorder, and
  a message that still cannot be attributed is logged and emits
  `[:alternera_proxy, :websocket_recorder, :message_unattributable]`. The
  in-memory session limit bounds only the stats cache.
- **L1.2 Gap visibility.** An oversized message skips that message only,
  counted on `websocket_sessions.messages_recording_skipped`; the stream
  keeps recording. Only a malformed stream or an inflate failure stops
  recording, and that stamps `websocket_sessions.recording_stopped_reason`.
  A skipped message must never look like "no traffic". (The oversize skip
  was later made unreachable by the bounded-prefix capture below; the
  column and the stop reason remain.)
- **L1.3 Retry until durable.** No buffer deletes a batch on failure.
  `Proxy.RecordingRetry` classifies insert errors by SQLSTATE class into
  retriable and poison, inserts idempotently on client-generated UUID keys
  with `on_conflict: :nothing`, and salvages a poison batch row by row.
  Retriable failures keep the rows and retry on a one-second tick, in
  direct mode too. Quarantine of a poison row is the only removal, and it
  is loud: `:poison_row_quarantined` telemetry plus an error log.
- **L1.4 Crash safety.** `Proxy.RecordingBufferTables`, a logic-free first
  child of `Proxy.Supervisor`, owns every recording-buffer ETS table, so
  queued rows survive a buffer process crash; a restarted buffer drains
  what it finds.
- **L1.5 Lost bodies are marked.** Every body-storage failure path (a
  mid-stream spill-file write, a staged-body read, a store error) records
  `storage_type: :capture_failed` with `is_truncated: true` and the honest
  size, so a lost body is distinguishable from an empty one.
  `Streaming.Recording` never reroutes such a map through the recorder
  pipeline.
- **L1.6 Low-volume writers retry.** `ConnectionRecorder` retries every
  transient error class, not only connection errors; the direct exchange
  insert and `CertificateErrorRecorder` retry too.

A companion trap found during this work: `H2HolderCodec.send_inbound/2`
swallows inbound socket send errors with a warning and continues. That is
the same class of bug and should fail the connection instead; it is tracked
in `TODO.md`.

## L2. Visibility for losses that remain by configuration

With backpressure, capacity overflow produces no gaps. What remains is
deliberate, tenant-configured skipping (the HTTP rate-limit gate, recording
pause, the WebSocket rate limit) and quarantined poison rows. Those must be
visible as what they are: a configured skip must never look like no
traffic. The row-level markers exist (`recording_stopped_reason`,
`messages_recording_skipped`, `capture_failed` bodies). Per-tenant windowed
skip counters and a monitor surface for them are still open.

## L3. The WebSocket recording pipeline

`record_message` runs entirely in the caller, the relay process: rate-limit
check, per-session counters through `:ets.update_counter` on a table owned
by `RecordingBufferTables`, masking, preview and the storage-tier decision,
after which the size-bounded row goes straight to
`WebSocketMessageBuffer`. The recorder singleton keeps only session
lifecycle: create, connect, close, cleanup and gap stamping. The
mailbox-cap drop that shed messages at a thousand queued casts is gone; no
drop path remains on the message pipeline. Work parallelises across relay
processes and the database side already batches. The per-session stats
update that used to run every tenth message was later replaced by
`WebSocketSessionStatsSweeper`, one bulk update per tick for every changed
session, read from the same counters table.

## L4. Backpressure at a watermark

Built for `WebSocketMessageBuffer`; `ExchangeBuffer` and the execution
buffer followed on 2026-11-02 (below); parked for the other two.
The design:

- Watermarks are queue depth in rows, global per buffer, operator-tunable.
  Depth suffices because every queued row is size-bounded before it is
  queued: masked and truncated to the inline threshold, or already spilled
  to a file. Depth times bounded row size is a hard memory bound.
- The producer inserts its prepared row straight into the buffer's ETS
  table and reads the table size. Above high water it makes a blocking
  `GenServer.call(buffer, :await_capacity, timeout)` that the buffer
  answers once the drain crosses low water. That is the idiomatic answer
  to overload; polling the mailbox and shedding is the documented
  anti-pattern and is what was deleted.
- Each protocol pushes back through its own flow control: a blocked relay
  stops reading its sockets and TCP windows fill; the HTTP/1.1 forwarder
  defers the next read; the HTTP/2 codec stops reading and withholds
  window updates. An idle tenant's traffic is untouched.
- Per-tenant fairness was deferred until a noisy-neighbour problem is
  observed; the message buffer has it (below), because its global
  watermark is what creates the neighbour problem: without a share, one
  tenant's flood holds every tenant's relays. Reusing the `StreamBudget` admission governor as an adaptive
  layer was considered and dropped: it cannot reach traffic already in
  flight, which is the case that matters.

**The message buffer.** `WebSocketMessageBuffer` holds its producers above
200,000 rows until the drain reaches 100,000 (`high_water_rows`,
`low_water_rows` under `config :alternera_proxy,
:websocket_message_buffer`), with an unbounded wait. Between the marks
the room is divided per tenant: a tenant that holds more than its share
of the high mark (the mark divided by the tenants with rows buffered) is
held from low water, the others only from high water, and a tenant alone
has the whole mark. It was built
without waiting for a deployment to show the queue growing, because of
who the producer is: one WebSocket peer, on either side of the relay, can
produce rows at wire speed for as long as it likes, and the only other
brake is the tenant rate limit, which is off by default. The marks come
from the table below: the heavy tier stays under the high mark and is
never held, and the overload tier is held at half of its measured peak.
They have not been confirmed by a load-test run with the watermark in
place.

**The exchange and execution buffers** got the same watermark on
2026-11-02, from the pipeline architecture review rather than from a
deployment: a database outage grew both at the ingest rate with no bound
at all, and the mechanism was already built. It is shared as
`Proxy.RecordingWatermark`. `ExchangeBuffer` holds the connection process
before it starts the recording task (holding the task would hold the
row's memory as the table does), at 100,000 and 50,000 rows, lower marks
than the message buffer's because an exchange row carries its headers
and two body previews, with the same per-tenant share.
`Pipelines.ExecutionBuffer` holds whoever calls `enqueue/1`, in practice
the exchange buffer's flusher, at 200,000 and 100,000 rows with no share:
its hold reaches the clients through the exchange buffer. Neither mark
has been confirmed by a load-test run.

**A database outage, per tenant** (2026-11-02). The watermark turned an
outage from unbounded memory growth into a hard stall of every recording
connection, which is the policy above, and not what every tenant wants:
a compliance tenant records for the audit and wants the stall, a tenant
using the proxy for routing or mocking wants its traffic through and
does not mind a gap in the monitor. So the choice is the tenant's,
`database_outage_policy`, with `hold` the default so the policy stands
unless a tenant opts out. `pass` lets the traffic through and sheds its
recording; `refuse` answers 503 with `Retry-After` at the door instead of
hanging, because a halt that hangs is the worst of both: the client times
out anyway and every held connection pins a socket and a process here.
Three things make it honest. It applies only where the hold would apply,
above a buffer's high mark while `Proxy.RecordingOutage` says the
database is away, so a short outage costs a `pass` tenant nothing and
the never-drop path stays the default below the marks. What is shed is
counted per tenant and kind and raised as a notification when the
database returns, so a gap in the monitor is never a mystery. And the
setting is readable while the database is away, which took fixing
`SettingsCache` first: a failed load used to come back as an empty tenant
list and empty the cache at the first refresh of an outage. Spilling the
buffers to local disk during an outage, which would give every tenant
both halves, was weighed and left for a deployment that asks for it.

**Measure-first** still holds for `WebSocketSessionBuffer` and
`TestExecutionBuffer`. After L1 and L3, load
tests at every tier landed every row, so their watermark machinery is
built only if a real deployment shows the queues growing. The tripwire is
`Telemetry.RecordingBufferDepth`: a one-second sampler over all four
recording buffers (ETS depth and mailbox length), emitting
`[:alternera_proxy, :recording_buffer, :depth]`, tracking high-water maxima
and logging a throttled warning past a depth of 5,000. It observes only. A
deployment that logs that warning repeatedly under sustained load, not
bursts, is the trigger; size the watermark from the numbers below.

| Load tier | Message rows | Peak buffer depth | Outcome |
|---|---:|---:|---|
| light | 40,012 | 39,141 | all landed, drained in seconds |
| heavy | ~120,000 | 119,909 | all landed, drained in seconds |
| overload, 400 connections | ~400,000 | 399,924 | all landed, drained in about two minutes |

Zero loss at every tier, 560,392 of 560,392 rows, with the relay unaffected.
Depth scales with burst size: the buffer absorbs the burst in memory, about
1 GB at the 400,000-row peak, and repays it within minutes. Unbounded growth
needs sustained input above the bulk drain rate, tens of thousands of rows
a second indefinitely. Recording visibility lags after a burst; rows land
late but they land.

## Bounded-prefix capture

The frame recorder was the one component still assembling whole payloads in
memory, up to 16 MiB per message, only for storage to keep 64 KB. It now
behaves like the other recorders: frame headers are parsed and payload bytes
consumed chunk by chunk with offset-aware unmasking, never a whole frame in
memory. A per-message `BodyTee` in `:truncate` mode keeps the first
`capture_threshold` bytes (the inline storage threshold, 64 KiB by default)
and counts the rest, so every message records with its captured prefix,
its true `payload_size` and `is_truncated`. Permessage-deflate inflates
incrementally with the zlib context preserved across chunks; output past
the threshold is discarded but counted, so a deflate bomb records
truncated. `@max_inflate_output` (16 MiB) remains as a CPU ceiling only, and
hitting it or a malformed stream is the sole remaining recording stop.
Whole-payload file storage for WebSocket messages was dropped: only the
first 64 KB is recorded. Masking and preview run on the captured prefix, so
a secret spanning the boundary is neither stored nor maskable.

## Live-tail freshness gate

The lossless backlog drain broadcasts a live-view update per insert, and
`StreamBuffer` measured age from enqueue time, so after a burst the
monitor streamed minutes-old rows as news. `StreamBuffer.fresh?/2` gates
the live-tail broadcast on capture-time age (5 seconds by default) in the
high-volume producers. Late rows are still recorded and visible in history;
they are just not announced.

## Audit: the same two bug classes elsewhere

A sweep for whole-payload-in-memory and stale-broadcast-as-live found and
fixed:

- The storage-side decompression bomb. One-shot decompression had no output
  cap, so a 64 KB compressed body could inflate to gigabytes on the
  recording path. `Compression.decompress_capped/3` streams input through
  the existing streaming decompressors and aborts at
  `Defaults.max_decompressed_body_bytes` (32 MiB by default); over the
  ceiling the compressed bytes are stored as captured.
- Staged-body realisation. A spilled body past the same ceiling is stored
  verbatim, compressed as captured, instead of being read whole and
  decompressed without a cap.
- Three more ungated live-tail broadcasts: the direct exchange insert path,
  `TestExecutionBuffer`, and session-created broadcasts (session updates
  stay ungated on purpose, since a late close is fresh news).

Audited and judged lower risk, still open: the HTTP/2 deferred-data path
lacks the raw-byte cap in one edge, file-backed HTTP/1.1 mocks read the
whole file before chunking, the replay executor buffers the whole response,
pipeline-execution broadcasts carry save time rather than request time, and the
monitor orders by arrival rather than embedded timestamp.

## Spill to disk (not decided)

A future relief valve for tenants that cannot accept stalls, recorded so the
reasoning is not lost. OTP's `:disk_log` is the building block: append-only
term logs with synchronous writes, wrap logs whose rotation is a drop and
so must itself trigger backpressure one level out, crash repair on reopen,
and `chunk/2` for a drainer that bulk-inserts and checkpoints. Two
properties make the pipeline well-shaped for it: every row carries a UUIDv7
primary key minted before queueing, so replay is idempotent, and the live
monitor reads from `StreamBuffer` rather than Postgres, so ingest lag
degrades history only. Overflow-only spill keeps one write path for the
normal case; WAL-first decouples the database entirely at the cost of a
disk write per message. Parked because it adds spool lifecycle, ingest
checkpointing, startup drain and disk telemetry without changing what had
to be built first, and the L4 blocking point is the seam where it would
slot in.
