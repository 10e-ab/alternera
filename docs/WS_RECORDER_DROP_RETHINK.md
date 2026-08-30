# Recording Loss Policy — Rethink (rev 7, 2026-07-04 — decisions final)

**Johan's directive:** recordings are NEVER dropped under load. If recording
can't keep up, apply **backpressure and slow the traffic down** — for ALL
protocols (WS, HTTP/1.1, HTTP/2), not just WebSocket. Caps like "1000 in queue →
drop" are unacceptable; a queue reaching its high-water mark means the producers
wait, not that data is shed. Loss paths that backpressure can't prevent (insert
failures, crashes) are bugs: retry-until-durable plus loud visibility, never
silent deletion. Sole exception: a genuine Postgres OUTAGE may drop — with
mandatory user notification (see Decisions).

**Rev 6:** all decision points resolved (backpressure always; outage-mode
notification; work lands in the current 024 spec; global queue-depth watermarks
with blocking-call backpressure — per-tenant/bytes variant rejected as
over-engineered; queue-depth pressure feeds the existing `StreamBudget` AIMD as
the adaptive governor, watermark blocking stays as the hard backstop). Rev 2
established the full loss-point inventory and the root-cause correction below;
both stand. Drop-policy options were removed in rev 3.

---

## Root-cause correction (important)

The handoff assumed the 1.07M dropped WS recordings were "single-insert DB drain"
and prescribed "batch the WebSocketRecorder inserts". **That remedy targets the
wrong hop.** Batched inserts already exist: `WebSocketMessageBuffer` is an adaptive
direct↔bulk buffer (50 ms flush, 200/batch), same design as `ExchangeBuffer`.

The actual bottleneck is the **singleton `WebSocketRecorder` GenServer**: every
message's payload work — `RateLimitChecker` call, `DataMasker.mask_body/2`,
`String.printable?/1` full-binary scans (twice: masking guard + preview), preview
generation, storage-tier decision, occasional file I/O, plus a `Task.start` stats
UPDATE every 10th message — runs serially in ONE process. At ~26–31k msg/s that
process saturates a core, its mailbox passes 1_000, and `record_message/4` starts
shedding at the front door. Batching the DB even harder changes nothing.

> Since 2026-08-30 the per-10-messages stats UPDATE is gone entirely.
> `WebSocketSessionStatsSweeper` writes the live tallies for ALL changed
> sessions in one bulk UPDATE per tick, straight from the L3 counters table —
> a fixed ~1 checkout/second instead of a checkout per 10 messages per
> session. It was the largest unbatched TrafficRepo writer left, and under WS
> load it was taking `:queue_timeout` errors of its own.

Structural consequence: `WebSocketFrameRecorder` is not a process — it's a struct
`feed/2`-driven **inside each relay process**. So the per-message CPU work can move
into the relay processes (parallel across sessions, natural per-session
backpressure point), leaving the singleton out of the per-message hot path
entirely.

---

## Complete inventory of recording-loss points (sweep finished 2026-07-04)

Genuine **data loss** (recording rows/bytes that never reach the DB), worst first:

| # | Location | Mechanism | Visibility today | Per-tenant? |
|---|----------|-----------|------------------|-------------|
| 1 | `websocket_recorder.ex:396-404` (+ limit checks `:264-278`, `:344-350`) | Over `websocket_max_in_memory_sessions`: session row IS created but not tracked in memory → **every subsequent `record_message` for that session hits `nil` and is dropped with NO log, NO counter, NO marker** | one-time warning at session create only | No (node-global) |
| 2 | `websocket_frame_recorder.ex:147/277/320/330` | Oversized (>16 MiB declared / reassembled / inflated) OR malformed frame → `go_dead/1` → recording stops for the **rest of the session/direction**; every later message silently unrecorded | `Logger.warning`/`debug` once | No (module const) |
| 3 | `websocket_recorder.ex:147-154` | Mailbox ≥ 1_000 → cast dropped (the W5.2 load-test drop; 1.07M on 2026-07-04) | atomics counter + throttled log (1st, every 1_000th) | No |
| 4 | `exchange_buffer.ex:448-465` | Bulk-insert error or `Postgrex.Error` → batch **deleted from ETS** ("avoid retrying failed records") → permanent loss | `Logger` + telemetry `:bulk_insert_failed`/`:rejected` | No |
| 5 | All 3 adaptive buffers (`exchange_buffer.ex`, `websocket_message_buffer.ex`, `websocket_session_buffer.ex`) | ETS buffer table **owned by the GenServer**; on crash the table dies with every unflushed row; `terminate/2` flush covers graceful shutdown only, and brutal kill skips it. NB: the WS buffers have **no `Postgrex.Error` rescue** in `flush_batch/2` — a constraint violation crashes the GenServer and torches the table | none (crash) | No |
| 6 | `http_exchange_recorder.ex:993-1000`, `:1105-1108`, `:1040-1049` | Body-storage/staged-file failure → exchange row recorded with **empty body, honest `size`, `is_truncated: false`** — indistinguishable from a genuinely empty body | `Logger.error` | No |
| 7 | `body_tee.ex:430-441` (`capture_failed?` via `:166-203`, `:250-277`) | Mid-stream spill-file write failure → same unmarked empty-body-with-size shape as #6 | `Logger.error`/`warning` | No |
| 8 | `connection_recorder.ex:62/167/219/321` | Retry/backoff covers ONLY `DBConnection.ConnectionError`; any other insert error (constraint, encoding, bug) swallowed after log. Also `dump_uuid/1:377` nulls a bad `tenant_id` silently | `Logger.error` | No |
| 9 | `rate_limit_event_logger.ex:23/54/82` | Fire-and-forget `Task.start`, no retry — insert error is log-only; task/node death loses the event tracelessly | `Logger.error` | No |
| 10 | `http_exchange_recorder.ex:609-654` | Non-buffered direct insert has only a `{1,_}` case clause → failed insert raises `CaseClauseError` into the `Task.start` rescue → row lost | `Logger.error` (via rescue) | No |
| 11 | `streaming/recording.ex:305-368` | HTTP SUCCESS rows skipped by tenant rate-limit gate / recording pause; skip count invisible (`ctx.failure?: true` bypasses — keep that) | nothing | Yes (limits exist; the *skipping* is invisible) |
| 12 | `websocket_recorder.ex:493-501` | WS analogue of #11: rate-limited message → stats counted, no row | per-message `Logger.warning` | Yes |

**Not data loss** (verified): `body_tee.ex` `:truncate` overflow (marked
`is_truncated: true` + true `total_size`); WS oversize payload truncation
`websocket_recorder.ex:867-907` incl. file-fallbacks (marked); StreamBuffer drops
(display-only, `dropped:` reported); WS/session buffers **retain** rows on insert
failure and retry next flush (lossless but unbounded — note the inconsistency with
ExchangeBuffer #4); ConnectionRecorder/stats broadcast rescues (display-only).

---

## Constraints any rework must keep

- No unbounded mailbox/queue growth — the pre-W5.2 recorder would OOM the node
  under today's load, killing relay AND recording for all tenants. Backpressure
  satisfies this: a blocked producer IS the bound; queues are capped by watermark,
  not by shedding.
- **Relay latency IS coupled to recording throughput — by design (rev 3).** When
  recording saturates, traffic slows. (Overrides the rev 2 constraint that tried
  to keep the default path decoupled.)
- **No Postgres-outage exception (rev 7, supersedes rev 4):** a dead DB is
  handled by the SAME watermark blocking as a slow one — traffic stalls until
  it returns. "It's a db-based app; if the DB is down, so be it." Nothing is
  ever dropped, anywhere, for any reason.
- Failure recordings must always record (`ctx.failure?` bypass).
- A recording *error* (crash, bad insert) must still never corrupt forwarding —
  blocking is fine, crashing the relay is not.

---

## Design (rev 3: backpressure everywhere, drops are bugs)

### L1 — Outright bugs: every silent-loss path fixed — ✅ IMPLEMENTED 2026-07-04

Implementation notes (all six fixed; committed `cd0de729`):

- **New shared modules:** `Proxy.RecordingRetry` (SQLSTATE-class error
  classification retriable/poison, idempotent `insert_classified` with
  `on_conflict: :nothing` on client-generated UUID PKs, row-by-row poison
  salvage) and `Proxy.RecordingBufferTables` (logic-free first child of
  `Proxy.Supervisor` that owns all recording-buffer ETS tables so queued rows
  survive buffer crashes; buffers drain leftovers at init).
- All four buffers (Exchange/WSMessage/WSSession/TestExecution): retriable
  failures retain rows + retry tick (1 s) even in direct mode; poison batches
  salvage row-by-row; quarantine is the only removal and is loud
  (`:poison_row_quarantined` telemetry + error log). Single-insert failures
  park the row in the buffer instead of dropping.
- WS message recording no longer depends on the recorder's in-memory session
  map: `session_ctx` (session_id, db_id, tenant_id, upstream_url) rides every
  `record_message` cast from `WebSocketUpgrade` → `FrameRecorder`. Bare-ref
  fallback logs + emits `[:reactive_proxy, :websocket_recorder,
  :message_unattributable]`.
- FrameRecorder: oversized frame/fragment-total → skip THAT message
  (`skip_remaining` byte consumption), count on
  `websocket_sessions.messages_recording_skipped`; only malformed stream /
  PMD inflate failure still stop recording, stamping
  `websocket_sessions.recording_stopped_reason` (migration
  `20260704153745`).
- Lost bodies: `storage_type: :capture_failed` (+`is_truncated: true`, honest
  size) on all body-storage failure paths (BodyTee mid-stream write failure,
  staged-body read failure, store_body errors); `Streaming.Recording` never
  reroutes a capture_failed map through the recorder pipeline.
- Low-volume writers: ConnectionRecorder retries ALL transient classes (not
  just ConnectionError); RateLimitEventLogger retries with backoff instead of
  fire-and-forget; HttpExchangeRecorder direct insert retries (the `{1,_}`
  CaseClauseError hole is gone); CertificateErrorRecorder retries.
- NOT yet touched (L3/L4 scope, by design): the W5.2 mailbox-cap drop in
  `record_message/4` — it is replaced by the pipeline restructure +
  watermark backpressure, not patched.
- Verification: full `mix precommit` green (2,990 tests, 0 failures). Three
  additional bugs found and fixed during verification:
  1. `bridging_h2_to_h1_e2e_test.exs` W2 pause/resume flake (~1-in-6 on the
     PRISTINE base too) — test-harness bug: `drain_until_idle` ignored
     `ps.pending`, dropping a DATA frame that rode the same TCP batch as the
     response HEADERS. The proxy was delivering all bytes correctly.
  2. The L1.2 gap-stamp UPDATE originally ran inline in the
     `WebSocketRecorder` singleton's handle_cast — blocked the hot path and a
     dying DB owner could kill the recorder. Moved to a crash-isolated
     spawned writer (`spawn_gap_writer`).
  3. `stream_budget_test.exs` "reduces budget by 20%" flake — missing the
     utilization-pin defense its sibling tests use, so the AIMD recovery tick
     could outgrow the `== 800` assertion window.
- Follow-up worth doing (found during the hunt, NOT fixed): `H2HolderCodec.
  send_inbound/2` (`h2_holder_codec.ex:4321`) swallows inbound socket send
  errors with a warning and keeps going — a genuinely failed send would
  corrupt the H2 framing for that connection. Same swallow-and-continue class
  as the L1 bugs; should fail the connection instead.

1. **#1 in-memory session limit:** a `nil` session lookup must never be a silent
   no-op. Make message recording not depend on the in-memory map at all (the
   buffered session path already returns the DB id at create time) — the limit
   then bounds only the stats cache, not recording.
2. **#2 frame-recorder `dead` scope:** an oversized message skips THAT message
   only (consume its bytes, stamp an `oversize_skipped` marker/count on the
   session) and recording continues. `dead` remains only for a genuinely
   unparseable stream — and must stamp the session row
   (`recording_stopped_reason`) so the gap is visible, never inferred.
3. **Insert failures — retry until durable, never delete:** ExchangeBuffer's
   delete-batch-on-failure (#4) is removed; all three buffers converge on
   retry-with-backoff (ConnectionRecorder's pattern, widened beyond
   `DBConnection.ConnectionError`). Retention while retrying is bounded by the
   same watermark that drives backpressure (L4) — the queue holds, producers
   wait, nothing is deleted. Poison rows (e.g. constraint violations that can
   never succeed) are quarantined visibly (dead-letter + session/tenant marker),
   not dropped. Add the missing `Postgrex.Error` rescue to both WS buffers.
4. **#5 crash-loss:** buffer ETS tables get an heir/owner outside the GenServer
   so a crash doesn't destroy queued rows; restart re-attaches and drains.
5. **#6/#7 unmarked bodies:** introduce a `capture_failed` body-storage marker
   (or `is_truncated` + reason) so a lost body is distinguishable from an empty
   one — and where the bytes are still in hand, prefer retry over giving up.
6. **#8/#9/#10:** widen ConnectionRecorder's retry; fix the `{1,_}`-only case
   clause in `do_direct_insert`; route rate-limit events through a retried
   writer instead of fire-and-forget `Task.start`.

### L2 — Visibility for the losses that remain *by configuration*

With backpressure, capacity overflow no longer produces gaps. What remains is
**deliberate, tenant-configured skipping** (#11 HTTP rate-limit gate / recording
pause, #12 WS rate limit) and quarantined poison rows (L1.3). These still must be
visible:

- Per-tenant windowed skip counters `(tenant_id, window, kind, reason, count)`
  + telemetry + monitor UI ("N exchanges not recorded: rate-limited/paused").
- Session-row markers where a parent row exists (`recording_stopped_reason`,
  oversize-skip counts, body `capture_failed`).
- A configured skip must look like a configured skip — never like no traffic.

### L3 — Restructure the WS recording pipeline (raises the ceiling)

Backpressure with today's throughput ceiling would slow traffic constantly; the
singleton bottleneck goes away first:

- Per-message payload work (masking, printable scans, preview, storage-tier
  decision) moves out of the `WebSocketRecorder` singleton into the relay
  process, right where `WebSocketFrameRecorder` completes a message.
- Per-session byte/message counters via ETS `update_counter`; the singleton keeps
  session lifecycle (create/connect/close) only.
- `record_message` goes relay → `WebSocketMessageBuffer` directly. The
  mailbox-cap drop point (#3) is deleted outright.
- Work parallelizes across relay processes; the DB side already batches.
  Order-of-magnitude headroom expected before backpressure ever engages.

### L4 — Backpressure at the watermark (THE overflow behavior)

- **Watermarks are QUEUE DEPTH, global per buffer (decided rev 5 — simplicity
  wins):** high/low watermarks in rows, not bytes. Depth is sufficient because
  after L3 every queued row is size-bounded — the payload is masked and truncated
  to the inline threshold (or already spilled to a file, leaving a path) BEFORE
  queueing — so `depth × bounded-row-size` is a hard memory bound. Defaults far
  above the old 1_000 mailbox cap (which existed only because the mis-shaped
  pipeline queued FULL payload binaries in a process mailbox).
- **Mechanism (idiomatic OTP — producer waits, never polled-and-dropped):**
  producer inserts the prepared row directly into the buffer ETS table (no
  GenServer hop on the hot path), checks `:ets.info(table, :size)` (O(1)).
  Under high-water: continue. Over high-water: blocking
  `GenServer.call(buffer, :await_capacity, timeout)` — the buffer replies when
  the drain crosses low-water. This is the standard Erlang overload answer
  (blocking call as backpressure; cf. GenStage demand, Erlang-in-Anger overload
  chapter). Polling `message_queue_len` and shedding — the W5.2 approach — is
  the documented anti-pattern and is deleted.
- **Per-tenant fairness: deferred.** Per-tenant pending counters/budgets are easy
  to add on top of the same mechanism later IF a noisy-neighbor problem is
  actually observed; not in scope now. The depth watermark itself is
  operator-tunable config (not a per-tenant setting).
- **AIMD integration (decided rev 6 — reuse `StreamBudget`):** recording-queue
  depth becomes a pressure INPUT to the existing AIMD admission system.
  Crossing a soft threshold (well below high-water) triggers the existing
  gentle-decrease pressure report (`stream_budget.ex:174`) → admission shrinks →
  H2 clients get a real `SETTINGS max_concurrent_streams` slowdown signal →
  queue drains → additive recovery. The governor keeps the system away from the
  wall so the blocking watermark rarely engages. The watermark stays as the hard
  backstop because AIMD only controls ADMISSION of new streams/requests — it
  cannot throttle traffic already in flight (a long-lived WS session pumping
  30k msg/s, a streaming H1 body), and AIMD converges on average, so a burst
  inside one tick (2 s) can still overrun. Governor = adaptive, backstop =
  guarantee; both are needed for "never drop" to be literally true.
- Over high-water, the producer **blocks** until low-water — for EVERY protocol,
  each via its native flow-control mechanism:
  - **WebSocket:** `record_message` blocks in the relay process → relay stops
    reading its sockets → TCP receive windows fill → client/server slow down.
  - **HTTP/1.1:** the forwarder defers reading the next request on the
    connection (and, while streaming a body through `BodyTee`, defers the next
    chunk read) while its recording buffer is over high-water.
  - **HTTP/2:** the holder/codec stops reading (and withholds WINDOW_UPDATE
    grants), letting H2 flow control push back per-stream/per-connection —
    same lever `StreamBudget` already uses for admission.
  - **Low-volume writers** (connection open/close records, certificate errors,
    rate-limit events): no traffic to slow — these are retry-until-durable
    (L1.3/L1.6); their producers block only if their bounded retry queue fills.
  True end-to-end flow control, naturally per-session/per-connection; an idle
  tenant's traffic is untouched.
- **Postgres down = backpressure like anything else (rev 7, supersedes the
  rev-4 outage mode):** Johan — "it's a db-based app; if the DB is down, so be
  it." Inserts fail retriably → buffers retain + retry (L1) → pending count
  rises → producers block at the watermark → traffic stalls until the DB
  returns, then everything drains and resumes. No drops, no special
  detection, no notification machinery.
- Surface backpressure: telemetry + monitor banner ("recording backpressure
  active — traffic throttled") whenever producers are blocked. This is also
  the only DB-outage signal, and it is sufficient.
- `:spill` (stage overflow to disk, ingest async) is a possible FUTURE relief
  valve for tenants who can't accept stalls; not in scope now, and it must be
  lossless if it ever lands. Design notes below.

---

## Spill-to-disk — design notes (⚠️ NOT DECIDED — Johan unsure, 2026-07-04)

Recorded for future reference only. **Nothing here is in scope**; the watermark
backstop above is what gets built. Revisit if backpressure proves too intrusive
in practice (e.g. a customer reports "the proxy slowed my test run").

**The Erlang-native building block is OTP's `:disk_log`** (Mnesia uses it for
its own WAL):

- Append-only term logs — the prepared `db_record` maps go in as-is.
  `log/2` = synchronous (durable-in-log before returning); `alog/2` = async
  (can lose on crash — the sync variant is the honest one for "never lose").
- **Wrap logs**: ring of N fixed-size segment files, rotation handled by OTP.
  Caveat: "wrap" = overwrite-oldest = a DROP. For us, disk_log filling past its
  own watermark must trigger backpressure blocking, one level further out —
  the guarantee chain stays intact, the wall just moves.
- **Crash repair on reopen** (scans + truncates a torn tail record) — the fiddly
  part of hand-rolled WALs, already done.
- `chunk/2` for the ingest side: a drainer walks the log sequentially,
  bulk-inserts to Postgres, checkpoints position.
- fsync nuance: `log/2` hits the log, not necessarily the platter; periodic
  `:disk_log.sync/1` (per flush tick) bounds power-loss exposure to ~one tick.

**Two properties make OUR pipeline unusually well-shaped for this:**

1. **Idempotent replay for free** — every recording row gets a `uuid7` PK at
   record time, before queueing, so ingest can be at-least-once with
   `ON CONFLICT DO NOTHING`. At-least-once + idempotent insert ≈ exactly-once,
   no ceremony.
2. **Live monitor doesn't wait on the DB** — the live view is StreamBuffer/
   PubSub, not Postgres reads. Ingest lag degrades history queries only.

**Two deployment shapes:**

- **Overflow-only spill:** normal path stays buffer→Postgres; at the watermark,
  divert to disk_log instead of blocking; drainer ingests when the DB catches
  up. Traffic never slows (short of disk trouble). Out-of-order arrival is fine
  (rows carry timestamps/sequence numbers). Two write paths = the complexity.
- **WAL-first (spill always):** every recording appends to the log; Postgres
  ONLY ingests from the log. One write path, DB fully decoupled — a Postgres
  outage becomes a non-event (log grows until recovery), which would DELETE the
  outage-mode machinery (decision 2) rather than add to it. Cost: every message
  pays a disk write; disk health becomes the thing you monitor.

Throughput math: ~30k msg/s × ~1 KB post-truncation rows ≈ 30 MB/s sequential
append — trivial for NVMe, amortized further by per-tick batched appends.

**Why it's parked:** more moving parts (spool lifecycle, ingest checkpointing,
startup drain of leftover segments, disk-space telemetry) and it doesn't change
what must be built first either way — L1 fixes, L3 restructure, and the
watermark are prerequisites for both futures. The blocking point IS the seam
where spill would later slot in.

---

## Decisions (Johan, 2026-07-04 — all resolved)

1. **Overflow behavior: backpressure, always. No drop mode, no per-tenant
   drop-vs-block choice.** (rev 3)
2. **Postgres outage: NO special handling.** (rev 7, 2026-07-04 — SUPERSEDES
   rev 4's outage-drop decision.) Johan: "if the DB is down it's all broken
   anyway." Producers block at the watermark like any other backpressure;
   traffic stalls until the DB returns; NOTHING is dropped, ever, no
   exceptions anywhere. The entire outage-mode apparatus (health tracker,
   drop counters, disk-file notification bridge, recovery stamping) is
   dropped from the design.
3. **Process: no new spec — this work belongs to the current spec
   (024-streaming-bridging).** Implement off this doc.
4. **Watermarks: global queue DEPTH per buffer, operator-tunable config.**
   (rev 5 — Johan challenged the rev 4 per-tenant/bytes design as
   over-engineered; queue depth is simpler and idiomatic, and rows are
   size-bounded post-truncation so depth bounds memory. Per-tenant fairness
   deferred until a noisy-neighbor problem is observed.)
5. ~~Reuse the existing AIMD system (`StreamBudget`) as the adaptive
   governor.~~ **DROPPED from scope** (rev 7 — Johan, after review of the
   reservations: AIMD can't reach in-flight WS/streaming traffic — the case
   that actually mattered — and its per-tenant budgets don't map onto the
   global recording queues without extra accounting machinery. The watermark
   alone is the guarantee; AIMD would have been optimization only.)

## Progress / session state (updated 2026-07-04, end of L1 session)

- ✅ **L1 COMPLETE and committed** (this doc's commit) — all six silent-loss bug
  classes fixed, full `mix precommit` green (2,990 tests, 0 failures). Details
  in the L1 section above, including the three extra bugs the verification
  gate surfaced (bridge-test harness flake, gap-writer isolation, StreamBudget
  test flake).
- ✅ **L3 COMPLETE (committed `bc851336`)** — `record_message/4` now runs ENTIRELY in
  the caller (relay) process: rate-limit check, per-session counters via
  `:ets.update_counter` on `:websocket_recorder_counters` (owned by
  `RecordingBufferTables`, row = {session_id, seq, bytes_sent,
  bytes_received, messages_sent, messages_received}), masking/preview/
  storage-tier decision, then the size-bounded db_record goes straight to
  `WebSocketMessageBuffer`. The recorder singleton keeps ONLY session
  lifecycle (create/connect/close/cleanup + gap stamping). The W5.2
  mailbox-cap drop (`over_record_mailbox_cap?`, 1_000-message shed) is
  DELETED — no drop path remains on the message pipeline. `update_stats` is
  inline ETS (runs before the close cast, so close snapshots always include
  final byte totals — stricter than the old cast/cast race).
  `record_close`/`cleanup_stale_memory` read + delete the ETS counters.
  Full precommit green (2,988 tests, 0 failures). NOT yet load-tested — the
  ~26-31k msg/s singleton ceiling should be gone, but verify with
  `./load_test/run_load_test.sh websocket -s 1` against a running server
  before trusting the headroom claim.
  Interim note (until L4): the `WebSocketMessageBuffer` cast mailbox is the
  remaining unbounded point under extreme load — much smaller exposure than
  before (casts carry truncated ≤inline-threshold payloads, buffer handle is
  O(1) in bulk mode), and L4's watermark + `:await_capacity` replaces it
  with blocking.
- ⏸ **L4 watermark: DEFERRED pending measurement (Johan, 2026-07-04).**
  Measure-first instead: L1 (retry, crash-safe tables) + L3 (de-singletoned
  pipeline, drop deleted) may already make queue overflow unreachable — the
  watermark/blocking machinery only gets built if data says the queues
  actually grow. Concerns that motivated deferral: the pending-counter is
  parallel bookkeeping that can drift; the blocking is invisible at the call
  site; and the problem may no longer exist post-L3.
- ✅ **Measure-first step:** `ReactiveProxy.Telemetry.RecordingBufferDepth`
  — 1 s sampler over all four recording buffers (ETS queued rows + process
  mailbox length), emits `[:reactive_proxy, :recording_buffer, :depth]`,
  tracks high-water maxima (`stats/0`, `reset/0` — query via tidewave),
  throttled warning past a 5_000 depth. Observes only; throttles nothing.

## Streaming bounded-prefix capture (2026-07-04, post-conclusion — committed `9aeff41f`)

Johan's review of the 64 KB/16 MiB explanation surfaced a design violation:
the frame recorder was the ONE component still assembling whole payloads in
RAM (up to 16 MiB per message) — against the streaming architecture — only
for storage to keep 64 KB anyway. Rewritten to match the other recorders:

- **Incremental consume:** frame headers parsed, then payload bytes consumed
  chunk-by-chunk (offset-aware unmasking) — never a whole frame or message
  in memory. Recording memory ≈ capture threshold + one socket chunk per
  direction, regardless of message size.
- **Per-message BodyTee (`:truncate`):** keeps the first `capture_threshold`
  bytes (inline storage threshold, 64 KiB default), counts the rest — same
  component + semantics as HTTP bodies.
- **EVERY message records** — captured prefix, TRUE `payload_size`,
  `is_truncated`. The 16 MiB cap and the oversize-skip path are DELETED
  (`messages_recording_skipped` column remains, currently unfed).
- **PMD inflates incrementally** (zlib context preserved across chunks and
  messages); output past the threshold discarded-but-counted. Deflate bombs
  record truncated. `@max_inflate_output` (16 MiB, opt-tunable) remains as
  a CPU-amplification ceiling only — hitting it (or a malformed stream) is
  the only remaining recording stop, stamped via `recording_stopped_reason`.
- **Dropped feature (Johan):** the `save_large_payload_to_file_domains`
  full-payload file storage for WS messages — "only record the first 64 KB".
  (BodyTee `:spill_to_file` mode can restore it, streaming, if ever wanted.)
- `record_message/5` carries `%{total_size, truncated?}`; masking/preview
  run on the captured prefix (a secret spanning the 64 KB boundary is no
  longer maskable — it isn't stored either).
- Full precommit green (2,998 tests).

## Live-tail freshness gate (2026-07-04 — committed `c6217aec`)

Observed after the load runs: the monitor kept streaming "new" WS messages
for minutes after a test — the lossless backlog drain fires a UI broadcast
per INSERT, and StreamBuffer's `max_message_age` measures from broadcast
enqueue (insert time), so minutes-old rows looked brand new.

Fix: `StreamBuffer.fresh?/2` (capture-time age, 5 s default) gates the
live-tail broadcast in the three high-volume producers
(WebSocketMessageBuffer, WebSocketSessionBuffer, ExchangeBuffer). Rows
landing late are still recorded and visible in history views — they just
aren't broadcast as news. Missing timestamps default to broadcasting.

## Pattern audit (2026-07-05): do the two bug classes repeat elsewhere?

Johan asked whether the two WS bugs (whole-payload-in-RAM; stale-broadcast-
as-live) exist elsewhere. Two full sweeps said yes. FIXED (this commit):

- **Storage-side decompression bomb (the sharp one):** `Compression`'s
  one-shot decompress had no output cap — a 64 KB gzip/br/zstd bomb inflated
  to GBs on the recording path. Now `Compression.decompress_capped/3`
  (streams input in 16 KB slices through the existing streaming
  decompressors, aborts at `Defaults.max_decompressed_body_bytes`, 32 MiB
  default) is used by `BodyStorage.maybe_decompress_body`; over the ceiling
  the compressed bytes are stored as-is.
- **Staged-body realization bound:** spilled-to-disk bodies past the same
  ceiling are stored VERBATIM (full bytes stay on disk, compressed as
  captured) instead of `File.read`-whole + uncapped decompress + redact.
  Guarded in `Streaming.Recording.realize_body_if_needed` (skip the
  realize tag) and defensively in `HttpExchangeRecorder.realize_staged_body`
  (`:too_large` → use storage map verbatim).
- **Three more ungated live-tail broadcasts** (same class as the freshness
  fix): `HttpExchangeRecorder.broadcast_complete_exchange` (the DEFAULT
  direct-insert path — twin of the gated ExchangeBuffer one),
  `TestExecutionBuffer` (now stores a wall-clock capture ts and gates
  `run_broadcast`), `WebSocketRecorder.broadcast_session_created`
  (gated on `connected_at`; session UPDATES deliberately ungated — a live
  close of an old session is fresh news and updates key in-place).

DEFERRED (audited, judged lower risk — backlog):
- H2 codec Phase-B `deferred_data` lacks H1's raw-byte cap in one edge
  (unsupported content-encoding / inspection `:over_time` + lying
  Content-Length, Phase-B body-matcher tenants only).
- File-backed H1 mocks read the whole mock file before chunking
  (operator-controlled size); could stream.
- Replay executor buffers the whole replayed response (admin tooling).
- Rule body-transform code is dead on the streaming path but still reachable
  via the legacy evaluator — deletion candidate.
- Connection-close broadcasts fire after retry backoff (~1.6 s bounded) —
  gate for consistency someday.
- Rule-execution broadcasts mint their timestamp at SAVE time, so a
  freshness gate is ineffective until the real request time is threaded
  through.
- Monitor consumer prepends by ARRIVAL order (`stream_insert at: 0`), never
  by embedded timestamp — producer gates are the only defence; consumer-side
  ordering would be sturdier.

## Measurements + CONCLUSION (2026-07-04, WS load tiers vs L1+L3)

Run on the dev box against the L1+L3 code (the same load class that dropped
~1.07M recordings pre-rework):

| tier | recordings | peak buffer depth (msgs) | result |
|------|-----------:|-------------------------:|--------|
| s1 light | 40,012 | 39,141 | all landed, drained in seconds |
| s3 heavy | ~120,000 | 119,909 | all landed, drained in seconds |
| s5 overload (400 conns) | ~400,000 | 399,924 | all landed, drained ~2 min |

- **560,392 / 560,392 message rows landed. ZERO loss at every tier,
  including overload.** Relay unaffected (100% success, ~80k msg/s offered).
- Depth scales ~linearly with burst size: the buffer absorbs the whole burst
  in memory (~1 GB VM growth at the 400k peak, recovered), flips to bulk
  mode, and repays within minutes. Burst-absorption, not runaway growth.
- Recording *visibility* lags minutes after a monster burst (rows land
  late) — lossless, just delayed.
- Unbounded growth requires SUSTAINED input above the bulk drain rate
  (tens of k msg/s indefinitely) — far beyond realistic traffic; even the
  overload tier sustains it only for seconds.

**CONCLUSION (Johan, 2026-07-04): the rethink closes here.** L1 (no silent
loss anywhere) + L3 (no drop path, de-singletoned pipeline) + the depth
sampler are sufficient. The L4 watermark stays a PARKED backlog item — the
production tripwire is the sampler's 5,000-depth warning: if a real
deployment logs it repeatedly (sustained, not burst), pull the watermark
design out of this doc and size it from these numbers (~2.5 KB/queued
message; bulk drain repaid 400k in ~2 min on dev hardware). Spill-to-disk
notes remain parked above for the same trigger.
- ⏭ **Then L2 surfaces** — monitor UI for the new markers
  (`messages_recording_skipped`, `recording_stopped_reason`,
  `capture_failed` bodies) + per-tenant windowed skip counters for the
  tenant-configured gates (HTTP rate-limit/pause, WS rate limit).
- Follow-up parked: `H2HolderCodec.send_inbound/2` swallows inbound socket
  send errors (see L1 verification notes above).
- Working tree clean as of 2026-07-05 (branch up to date with
  `origin/024-streaming-bridging`). The load-test / doc edits from the previous
  WS session (`load_test/load_test.exs`, `load_test/support/websocket_client.exs`,
  `docs/PROXY_PROTOCOL_FLOWS.md`) all landed (`218effea`, `65d0650c`, and
  siblings).
- Box fact: macOS clamps listen backlog to `kern.ipc.somaxconn=128`; don't run
  simultaneous connect bursts ≥1500 against one listener.
