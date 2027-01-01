# Enforcing a step's timeout

Design note, 2026-11-02. Status: option A built the same day (see
"What was built" at the end); the analysis below is as it was written
before building, on `main` at d78279bca (after PR #576, which moved the
HTTP/2 request-phase decision into a task). Decided 2026-11-02 after
review: the response side is in scope (see "The response side" under
option A and the recommendation); the first draft had left it to a
later note.

## The problem

Every pipeline step has a `timeout_ms` (default 10 s, at most 600 s) and
the runner hands each step `time_left_ms`, the lesser of that timeout and
the pipeline's deadline budget. For most plugins the number is advice.
The runner calls the plugin's phase inline, in the process that runs the
decision, and looks at the clock only when the call returns: a step that
took longer than its time has its result discarded and fails with
`timeout` (`Runner.overrun/6`), but it ran to its end. A Set step with a
2 s timeout that loops for a minute runs for a minute, and on HTTP/1.1
holds the client's connection for that minute; on HTTP/2 it holds its
stream's decision task, and in the response phase the whole connection.

A timeout that is written in the editor, stored on the step and shown in
the recording as the reason a step failed, but that does not stop
anything, is wrong. The user wants it enforced for every plugin. This
note maps how time is bounded today, measures what the ways of enforcing
it cost, and recommends one.

## How time is bounded today

### The runner's step

`Runner.run_step/3` reads the step's `timeout_ms` (default
`@default_timeout_ms`, 10 000) and the pipeline's budget left
(`budget_left/1`: the exchange's `budgets` entry under the frame's
`budget_key`, starting at `deadline_ms * 1000` µs). A step that starts
with no budget fails with `deadline` without running (`fail_step/4`).
Otherwise `run_step_within/5` sets `time_left_ms = min(timeout_ms,
max(budget_us / 1000, 1))`, and `run_step_ready/6` puts it in the step's
context, takes the clock and the reduction count, calls the step
(`call_step/3`), charges the elapsed time to the budget and runs the
outcome through `overrun/6` and `settle/5`:

- `overrun/6` turns a result that arrived after `time_left_ms` into a
  `{:failed, error, frame}` of type `timeout`, or `deadline` when the
  budget was the smaller bound. The step's writes are dropped with it.
- `settle/5` records an applied, skipped, responding or returning
  outcome; a failure goes to `fail_step/4`, which logs it, records a
  failed outcome with `error_type`, and applies the step's policy:
  `continue` returns `{:cont, frame}` with the frame as it was before the
  step, `fail` returns `{:error, error, frame}`, which stops the walk.
  A `timeout` that happened while the budget was the bound is recorded as
  `deadline` (`settle/5`'s `budget_bound?` clause); a task-run step's
  `timeout` failure goes through the same clause.

`call_step/3` dispatches: a Call step to `call_pipeline/3`, For each to
`for_each/3`, a head phase to `call_head/3`, a body phase to
`call_body/3`. Every plugin call ends in `invoke/4`, which sets the
`step_ran?` marker in the process dictionary and chooses where the call
runs:

```elixir
if Map.get(step, :run_in_task?) == true or heap != nil or holds_file?(args),
  do: invoke_in_task(step, phase, args, context, heap),
  else: run_materialized(step, phase, args)
```

`invoke_in_task/5` is the only enforcement there is. It starts the call
with `Task.Supervisor.async_nolink(Alternera.TaskSupervisor, …)`,
copying `SettingsCache.instance_pdict_entries/0` into the task and setting
`max_heap_size` when `heap` is given, then `Task.yield(task,
time_left_ms) || Task.shutdown(task, :brutal_kill)`. A task still running
at `time_left_ms` is killed and the step gets `{:error, "timeout", "the
step was stopped after N ms"}`; a task killed for its heap gets
`memory_limit`; any other exit `crashed`; a raise inside the task is
re-raised in the caller so `call_head/3`'s `catch` reports it as an
inline crash would be. The task's `$callers` names the decision process
(the test sandbox sees it). The task reports its reductions back
(`Reductions.add_elsewhere/1`).

So a task-run step's timeout is an ordinary step failure: it is recorded,
its policy applies, a `try`'s catch can take it, On error can answer it.
An inline step's overrun is the same failure, only later.

### Which steps are bounded, and how

| Step | Where the phase runs | Who stops it |
| --- | --- | --- |
| Request (`run_in_task?/1` true) | a task of the runner's | `Task.yield` at `time_left_ms`, then `brutal_kill`; the step also sets its own deadline from `time_left_ms` and passes what is left to `ForwardCall` as the call's `timeout_ms`. `ForwardCall` links its handler to the task, so the kill takes the handler and its upstream exchange with it |
| a body step on a body over 64 KiB (`heap_limit_words/3`), or on a file-backed body (`holds_file?/1`) | a task, under `max_heap_size` | the same yield and kill; the heap limit |
| Script | inline; the Lua call in a sandbox process (`Script.Sandbox`) | the decision process polls every 10 ms (`await/2`) and kills the sandbox at the deadline (`time_left_ms`); `Script.Reaper` sweeps every second and kills a sandbox 2 s past its deadline whose caller went away. A `pipeline.call` from a script runs in the decision process, bounded by the budget cap below |
| Call, For each | inline; the callee's steps in the same process | nothing mid-step. The callee runs on a budget capped at `min(budget, time_left_ms)` (`put_budget/2`), so its steps fail with `deadline` (reported as `timeout`, `call_failure_type/2`) when they *start* past the cap, and For each stops between items (`for_each_item/5`) |
| every other shipped plugin (Authorize, Configuration, Continue, Fail, Pivot, Respond, Return, Rewrite, Set, Store, Transform, Upstream, Validate) and an SDK plugin that says nothing | inline | nothing. The result is discarded after the fact (`overrun/6`) |
| a streaming filter (`stream_init/2`, `stream_chunk/2`, `stream_finish/1`) | inline in the codec, per chunk (`feed/2`) | nothing, and no timeout is defined for it: `feed/2` measures its time and reductions and that is all |

`stoppable?/1` is what the editor reads to show the Timeout field
(`StepBodies.stoppable?/3`, `Catalogue.stoppable?/1`): Script, Call,
For each and Request answer true; Set, Validate, Respond, Fail, Return
and Store answer false; a plugin that does not export it counts as
false. The SDK's trust section says it plainly: "an inline head step has
no timeout of its own (`time_left_ms` is advice)".

### Every place a plugin phase is called

All of them end in `invoke/4`, except the streaming filters.

- Head phases: `call_head/3` → `invoke/4`, from `run_request/2`
  (request), `run_response/3` (response) and `handle_error/6` (On error,
  in the phase of the error).
- Body phases: `call_body/3` → `call_held_body/3` → `invoke/4`, from
  `run_body/6`, which `Streaming.BodyRewrite.rewrite/7` calls on a held,
  decoded body in both codecs, and the preview and test run call
  directly.
- Streaming filters: `call_plan_body/4` calls `stream_init/2` inline in
  the request phase; `stream_chunk/2` and `stream_finish/1` are called by
  the codec through `PipelineHook.stream_chunk/2` and `stream_finish/1`,
  never through `invoke/4`.
- A `try`'s catch steps and On error's steps are head or body steps like
  any other, walked by `catch_error/3` and `run_on_error/6`. On error
  gets a budget of its own (`{pipeline_id, :on_error}`), the deadline's
  size.
- A pipeline call (`call_pipeline/3` → `run_callee/5` →
  `run_callee_flow/5`) walks the callee's nodes in the same process under
  the capped budget; a script's `pipeline.call` goes through
  `Plugin.Provisional.Calls.call/3` to the same `call_pipeline/3`, and
  For each calls it once per item.

### Where a decision runs

- **HTTP/2, request phase**: `H2HolderCodec.dispatch_admitted_stream/5`
  starts the decision in a task since 2026-11-02 (`start_decision/5`:
  `Task.Supervisor.start_child`, unlinked and **not monitored**; the
  task copies `SettingsCache.instance_pdict_entries/0`,
  `PipelineHook.decision_pdict_entries/0` (the test's engine instance) and
  `Logger.metadata/0` into itself and sends `{:pipeline_decision, sid,
  token, outcome}` back). The codec arms one timer per decision at the
  bound (`decision_bound_ms/0`: `config :alternera,
  :pipeline_decision_timeout_ms`, default `max_step_timeout_ms + 1_000`,
  601 s); at the bound `decision_timeout/3` kills the task, answers 502
  "the pipelines did not decide the request in time", resets the stream
  and releases it with `{:proxy_error, :pipeline_failed}`. While pending,
  the stream's DATA, trailers and window credits queue and are replayed
  after the decision (`replay_pending/3`). The request names the codec as
  `pipeline_owner`, so a cache flight the decision leads is led under
  the codec's pid (`Runner.flight_owner/1`), which outlives the task.
  Because nothing monitors the task, a task that dies for any other
  reason (a kill from outside, a VM heap kill) is not noticed until the
  bound: the stream waits up to 601 s. With `@max_pending_decisions`
  (32) streams already pending, or with no tenant, the codec decides
  inline in its loop (`decide_inline/5`).
- **HTTP/1.1, request phase**: `H1PoolForwarder.run_pipeline_engine/2`
  calls `PipelineHook.decide/4` inline in the connection process (the
  one `handle_connection/2` runs `loop/1` in), inside a `rescue` that
  logs an exception and goes on with the request unchanged. The
  connection process owns the client socket. Its `handle_connection/2`
  flushes the inbound-connection row in `try … rescue`, not `after`, so
  a `:kill` of that process drops the socket without a response to the
  client and never flushes the row.
- **Response head phase, both doors**: `ResponsePipelineTransforms.run/4`
  calls `PipelineHook.run_response/3` inline, inside a `rescue`: in the
  HTTP/2 codec's loop (`apply_response_transformations_to_decoded/3`),
  which serves every stream of the connection, and in the HTTP/1.1
  connection process (`maybe_apply_response_transformations/4`).
- **Body phases, both doors**: `BodyRewrite.rewrite/7` →
  `PipelineHook.run_body/6` inline in the same two processes.
- **On error for an upstream failure**: `PipelineHook.upstream_failure/5`
  inline in the same two processes.
- **Preview** (`Pipelines.Preview`): `Runner.run_request/2`,
  `run_response/3`, `run_body/6` and `handle_error/6` in the editor's
  LiveView process for a small exchange, or in a `start_async(:preview,
  …)` task over `@background_preview_bytes` (`handle_async(:preview,
  {:exit, reason}, …)` marks the preview failed). A step's Run also goes
  through `start_async(:run_step, …)`.
- **Pipeline test run** (`Pipelines.TestRun.guarded/2`): the whole run in
  a `Task.Supervisor.async_nolink` task with `Task.yield` at the run's
  cap (30 s default) and `brutal_kill`; a killed run is `{:error,
  %{reason: :timeout}}`.
- **A Request step's call** (`Proxy.ForwardCall`): the call is served by
  an H1 handler process linked to the step's task, so the task's kill
  takes the handler and its upstream exchange with it.

### What a task carries from the process that started it

A decision moved into another process has to bring, and today's two
tasks do bring:

- `SettingsCache.instance_pdict_entries/0`: a test's settings-cache
  instance (both tasks).
- `PipelineHook.decision_pdict_entries/0` →
  `Engine.instance_pdict_entries/0`: a test's engine instance (the HTTP/2
  decision task).
- `Logger.metadata/0`: the connection's log metadata; the runner reads
  `exch_id` and `trace_id` from it when the request has none (the HTTP/2
  decision task).
- `$callers`: set by `Task.Supervisor` itself, so the test sandbox and
  anything keyed on the caller chain work (`SettingsCache` reads it).
- `pipeline_owner` on the request: who leads a cache flight
  (`Runner.flight_owner/1`), so the flight is released with the stream,
  not with the task.
- `Runner.step_ran?/0`: a process-dictionary marker set in `invoke/4` and
  read by `Evaluator.evaluate_compiled/6` after a compiled cascade
  crashed, in the process that ran the cascade. It needs no carrying as
  long as the evaluator and the steps share a process, which they do in
  a decision task.
- `Reductions`: a per-process running sum; a task reports its own count
  back and the parent adds it (`add_elsewhere/1`).

### What happens today when a task-run step times out

The semantics the enforcement would have to keep or change, as the code
and the tests encode them:

| Situation | Today, for a Request step or a large-body step | Today, for an inline step |
| --- | --- | --- |
| policy `continue` | killed at `time_left_ms`; failed outcome `timeout`; the walk goes on from the frame before the step | runs to its end; result discarded; same failed outcome; same walk |
| policy `fail` | killed; `{:error, timeout}` stops the walk; the pipeline fails, the request gets the fail-closed answer unless On error answers | runs to its end, then the same |
| inside a `try` | the catch whose `errors` include `timeout` (or is nil) runs; `then: propagate` or continue (`catch_error/3`) | the same, later |
| On error | `handle_error/6` runs each candidate's On error with `error.type == "timeout"`, `error.step_id` and `error.step` naming the step, on a budget of its own | the same, later |
| inside a pipeline call | the callee fails; the Call step fails with the callee's error type (`call_failure_type/2`); the caller's policy, try and On error apply | the same, later |
| budget smaller than the timeout | the task is killed at the budget; the failure is recorded as `deadline` (`settle/5`) | discarded after the fact as `deadline` |
| preview, dry run | a Request step does not call (it describes); a played step runs for real with the same kill | the same discard; a looping step hangs the LiveView process or its async task |
| pipeline test run | the same kill inside the run's task; the run's own 30 s cap kills everything else | the run's cap is the only bound |

Tests that pin these semantics:

- `test/alternera/pipelines/budget_test.exs`: "a step that
  overruns its own timeout fails with timeout and its result is
  discarded" (an inline Sleeper of 40 ms under a 10 ms timeout: the
  moduledoc says "an in-process step is not interrupted"), "a deadline
  error under continue is recorded and the walk goes on", the
  `time_left_ms` arithmetic, and that the wait between phases is not
  charged.
- `test/alternera/pipelines/runner_failure_test.exs`: "a step past
  its timeout in its own process fails with timeout" (a large body, so a
  task), memory limit and crash reporting of task-run steps.
- `test/alternera/pipelines/try_catch_test.exs`: catches by error
  type, `timeout` among them.
- `test/alternera/pipelines/runner_error_test.exs`: the error
  catalogue's `timeout` entry ("step or upstream").
- `test/alternera/plugins/script_test.exs`: a script stopped at
  `time_left_ms`; `test/alternera/plugins/request_test.exs`: a
  call's `timeout` → 504.
- `test/alternera/pipelines/test_run_test.exs`: a run stopped at
  its cap.
- `test/alternera/proxy/streaming/h2_pending_decision_test.exs`: a
  decision past its bound is stopped and the stream answered 502; the
  next stream is not held.
- `packages/alternera_plugin_sdk/…/plugin/test/contract.ex`:
  `stoppable?/1` answers the same for empty options.

## What the mechanisms cost

Measured on 2026-11-02 on this Mac, a bare VM (`mix run --no-start`,
`ELIXIR_ERL_OPTIONS="+sbwt none +sbwtdcpu none +sbwtdio none"`),
20 000 iterations for primitives and 5 000 for decisions, one process,
no other load. The scripts are not in the repository. A request map of
25 headers (2.6 KB flat) and a one-plugin pipeline whose step adds a
header stand in for a decision; absolute numbers will differ on the
4-core CI host and under load, the ratios less so.

| Operation | µs per op |
| --- | --- |
| a request-phase decision, 1 step, inline (`Runner.run_request/2`) | 2.3 |
| the same, 3 steps | 4.9 |
| the same 3 steps with a watchdog armed and disarmed per step (ETS row + BIF timer) | 4.0 (within noise of inline) |
| 1-step decision in a `Task.Supervisor.start_child` task, reply by message | 8.6 |
| 3-step decision in such a task | 10.8 |
| 1-step decision in a bare `spawn_link`, reply by message | 5.7 |
| 3 steps, each in its own `Task.Supervisor.async_nolink` + `Task.yield` task (option B) | 45.8 |
| `spawn_link` + receive, request map copied in and out | 1.6 |
| `Task.Supervisor.async_nolink` + `Task.yield`, request map | 7.8 |
| `Task.Supervisor.start_child` + send/receive, request map | 3.8 |
| `spawn_link` + receive carrying a 70 KB binary (a refc binary: not copied) | 2.0 |
| arm/disarm by `erlang:send_after/3` to a watchdog + `cancel_timer` | 0.14 |
| arm/disarm by ETS insert + `send_after` + `cancel_timer` + ETS delete | 0.22 |
| arm/disarm by ETS insert + delete alone (a sweeper reads the table) | 0.09 |
| arm/disarm by two messages to a watchdog process | 0.44 |
| `Process.monitor` + `demonitor(flush)` | 0.15 |

What the numbers say:

- A task per decision on HTTP/1.1 costs about 6 µs over an inline
  decision when the pipeline is trivial, roughly 2.5× the decision
  itself, through `Alternera.TaskSupervisor`, which is one process
  per node that every `start_child` is a call into. A bare `spawn` is
  about half of that. Against what an HTTP/1.1 request costs end to end
  (a socket read, a parse, a dial or a pooled connection, the forward,
  the recording) it is small, but the end-to-end figure was **not
  measured** here; the load-test harness (`load_test/`, through the
  Observatory) can give it. HTTP/2 has paid this cost for every stream
  since 2026-11-02.
- A task per step is about 14 µs per step, 9× an inline step, and would
  be paid by every Set and Validate step of every request. Bodies are
  not the cost: a binary over 64 bytes is reference-counted and shared,
  not copied. The head view, the context and the result are.
- A watchdog armed per step costs under a quarter of a microsecond when
  arming is an ETS write and a BIF timer and nothing is sent to the
  watchdog unless a step actually overruns. Messages to a watchdog
  process per step cost twice that and put every step on its mailbox.
- What a kill costs when it happens was not measured and does not matter:
  it is the failure path.

## Options

### A. A watchdog that kills the decision process

**Mechanism.** One `Pipelines.StepWatchdog` process per node, modelled on
`Script.Reaper`, with an ETS table it owns. `run_step_ready/6` arms it
before `call_step/3` when the decision runs in a process that may be
killed, and disarms it after: arming is an ETS insert of `{ref, pid,
owner, step identity, exchange id}` and `erlang:send_after(time_left_ms,
Watchdog, {:overdue, ref})`; disarming is `cancel_timer` and an ETS
delete. The watchdog receives only fired timers. On `{:overdue, ref}` it
does `:ets.take/2`: an empty result means the step finished first and
the row is gone, nothing happens; a row means the step is still running,
and the watchdog sends the owner `{:pipeline_step_timeout, exchange id,
step}` and kills the pid. `take` is atomic, so there is no window where
a finished step's process is killed for a step that completed and
disarmed. The watchdog also monitors nothing and keeps no state beyond
the table; at a restart it reads the table and re-arms what is in it,
as the Reaper does. The Reaper's sweep is the precedent for a backstop
when a timer is lost.

The runner arms only when the process is disposable. The process that
starts a decision in a task says so (`Runner.killable/0`, a
process-dictionary flag set in the task, or a context key): the HTTP/2
decision task, a new HTTP/1.1 decision task, the preview's
`start_async` task, the test run's guarded task. A decision that runs
in the codec's loop, the connection process or a LiveView process is not
armed, so a kill never takes a client connection or a page, and those
places stay documented as unenforced until they move.

**HTTP/1.1 moves its decision into a task.** `run_pipeline_engine/2` and
`apply_pipelines_with_body/3` start the decision as `start_decision/5`
does on HTTP/2, with the same pdict and metadata copies and
`pipeline_owner`, and the connection process waits for the reply, since
HTTP/1.1 has one request in flight per connection and nothing to serve
meanwhile. The wait is a `receive` with the decision bound as its
`after`, so HTTP/1.1 gets what HTTP/2 got on 2026-11-02: a decision that
hangs ends with an answer, not a held socket. The connection process
monitors the task, so a task killed by the watchdog (or by the VM) is
noticed at once, not at the bound.

**HTTP/2 monitors its task.** `start_decision/5` adds a
`Process.monitor/1`; a `:DOWN` for a pending decision answers the stream
as `decision_timeout/3` does, with the step named when the watchdog's
message arrived first.

**The response side.** The response head phase and the held body phases
run inline in both codecs today (`ResponsePipelineTransforms.run/4` and
`BodyRewrite.rewrite/7`, see "Where a decision runs"), so a kill there
would take the connection. They move into tasks the same way, one task
per phase run, armed with the same flag:

- *HTTP/1.1*: `on_response_head/7` runs the response head phase, and
  `rewrite_response_body/4` the body phase once a held body is complete.
  Each becomes a task the connection process starts and waits for, with
  the decision bound as the wait and a monitor, as the request side
  does. The upstream socket is still owned by the connection process and
  nothing is read from it while the task runs, so there is nothing to
  queue; the only thing the connection does meanwhile is wait.
- *HTTP/2*: the upstream holder delivers a stream's response as
  `{:h2_stream, ref, event}` messages into the codec loop:
  `route_upstream_event/3` runs the head phase on the final `{:headers,
  decoded, _}` (`maybe_apply_response_transformations/3`, which skips
  interim heads and trailers), relays `{:data, …}` as it comes for a
  response with no body steps, and for one with body steps buffers the
  whole body and runs the body phase on its end
  (`rewrite_buffered_response/5`). Moving the head phase into a task
  means a stream whose response decision is pending queues the holder's
  DATA, trailer and end-of-stream events in order and replays them when
  the task answers, as `replay_pending/3` does for request DATA; a
  decision that answers in place of the upstream (`PipelineHook.stop/1`
  after the phase: a Respond step, On error) takes the queued data
  nowhere and cancels the upstream side as `answer_response_stream/5`
  does today. The body phase of a buffered response already has the
  whole body in hand and nothing more arriving, so its task has no queue
  to keep; the stream waits for the reply. Flow control toward the
  upstream while a response is queued (the holder's receive window for
  that stream) has to be looked at in the implementation: the request
  side withholds the stream's own window credit for queued bytes
  (`record_recv_held/4`), and the response side needs the equivalent so
  one slow decision cannot make the codec buffer an unbounded upstream
  body. This is the largest piece of the work, of the size of PR #576.
- *Body steps on bodies over 64 KiB* already run in a task of the
  runner's with a kill at their time left; they stay as they are.
- *On error for an upstream failure* (`PipelineHook.upstream_failure/5`)
  runs inline in both codecs too; it moves with the response head phase,
  since it runs at the same point.

**What it enforces.** Every step of every phase on both doors (request
head, request body, response head, response body, On error), and every
step a preview or a test run runs in a task, at the step's
`time_left_ms`, for every plugin. The streaming filters stay as they
are: they never had a timeout, run per chunk inside the codec's send
path, and are the one thing the user guide keeps saying is not bounded.
The decision bound stays the outer net, and `run_in_task?/1` keeps its
job: memory isolation and letting a Request step's socket close with
its task.

**What it changes for users.** An inline step that overruns ends the
decision: the request fails with `timeout`, the error names the step, the
step's policy, a `try` and On error do **not** run, because the process
that held the frame is gone. In a response phase the same failure
answers the client in place of the upstream's response, as a response
step that fails with policy `fail` and no On error does today, and the
recording keeps the upstream's head as `original_response`. Today's semantics for a task-run step
(policy, try, On error) stay for task-run steps. A pipeline that today
tolerates a slow step under `continue` and answers anyway would start
failing requests. The failure is recorded on the exchange with the step
named, but the outcomes of the steps before it are lost with the
process, unless the implementation writes the step outcomes so far into
the arm row (cheap: a list of outcome maps, copied once per step; a
decision to make in the implementation).

**Costs.** Under 0.3 µs per step; about 6 µs per task through the
supervisor (bare spawn: 3 µs), paid once per phase run that has steps
to run: on HTTP/1.1 the request decision and, when pipelines matched,
the response head and a held body's phase; on HTTP/2 the response
phases on top of the request task it already starts. A request no
pipeline matches starts no task on the response side. One ETS table
with one row per running step. No message to the watchdog on the normal
path.

**Risks.** A kill mid-step leaves nothing half done in the process, but
a step may have reached outside (a Store write, a call); the same is true
of today's task kills. The implementation must not arm in a process that
is not disposable, and a missed flag is a dropped connection: a test per
call site. The HTTP/2 fallback to an inline decision past
`@max_pending_decisions` would be unenforced; the cap could become a
queue instead. `Script.Sandbox` and `ForwardCall` already link or
monitor so a killed decision takes its sandbox or handler with it;
anything else a plugin spawned and did not link is leaked by the kill,
as it is by today's task kills.

### B. A task per step for every plugin

**Mechanism.** `invoke/4` sends every step through `invoke_in_task/5`.
Nothing else changes: the yield and kill are there, the step's failure
is `timeout`, policy, try and On error apply as they do for a Request
step today.

**What it enforces.** The same set of steps as A, and it covers the
response side and the preview without moving any phase out of the codec
loop or the LiveView, because the kill is of the task, never of the
caller. That is B's one structural advantage over A: no response-side
queueing on HTTP/2.

**What it changes for users.** Nothing in semantics: the only visible
change is that a step is stopped at its timeout instead of finishing
late. This is the semantic the tests already encode for task-run steps.

**Costs.** About 14 µs per step, 9× an inline step, on every step of
every request, every one of them a call into the one
`Alternera.TaskSupervisor` process. The head view and context are
copied into the task and the result out; bodies are shared. A Script
step would run its sandbox from a task: one more hop. A bare `spawn`
with a monitor instead of the supervisor would roughly halve the cost
and keep the `$callers` chain by hand. The 64 KiB heap-isolation
threshold would become a per-step decision of whether to set
`max_heap_size`, not of whether to spawn.

**Risks.** `Runner.step_ran?/0` stays correct (it is set in the parent).
`Reductions` are already reported back. The cost is paid by the
pipelines that need it least: the fast, trusted core steps.

### C. The honest no: keep inline execution, document the advice

**Mechanism.** No runtime change. The user guide says which plugins are
stopped and which are not; the editor hides the Timeout field for
plugins that are not `stoppable?`, which it already does; the SDK's
docs promote `run_in_task?/1` for any plugin that can wait or loop, and
`docs/WRITING_PLUGINS.md` says that a plugin that ignores `time_left_ms`
is the deployer's risk, as the Trust section already does.

**What it enforces.** Nothing new.

**What it changes for users.** Nothing. The user has said this is the
wrong answer; it is listed because it is the cheapest and because any of
the others must still say what is enforced where.

### D. Other shapes the code suggests

- **D1. Enforce the pipeline's `deadline_ms` as the hard bound, once
  per decision.** One timer at the decision's start, no per-step work.
  But the deadline is a budget of step time across phases, not a wall
  clock (the wait for the upstream is not charged), each matched
  pipeline has a budget of its own, and On error has another; a single
  wall clock per decision is what the HTTP/2 bound already is. This is
  the outer net, not the step's timeout.
- **D2. Tasks only for plugins outside a core allowlist.** B's semantics
  at B's cost only for SDK plugins; the core steps stay inline. It makes
  "enforced" depend on a list and leaves a core step unbounded, and the
  user asked for every plugin.
- **D3. `:timer.kill_after/2`.** OTP's timer server does what A's
  watchdog does, but every call goes through one `gen_server` and the
  kill carries no message to the owner. A's own process avoids the hop
  and tells the owner which step.
- **D4. A watchdog that only kills task-run steps.** Those already have
  `Task.yield`; nothing to gain.
- **D5. Re-decide with the step marked failed.** After A's kill, the
  owner could run the decision again with `{step_id, "timeout"}` in the
  request, and the runner would fail that step without calling it when
  the walk reaches it, so policy, try and On error apply exactly as
  today. It is only safe when no step with effects outside the exchange
  (`side_effect?/0`: a Request, a Store write) ran before the killed
  one; the arm row can carry that bit. Matching and the earlier steps
  run twice. This recovers today's semantics for the common case at the
  cost of a second decision on the failure path only. Worth keeping as
  a second step if the first cut's "the request fails" turns out too
  blunt; not recommended for the first cut.
- **D6. Checkpoint the frame before every step so the owner can
  continue the walk after a kill.** The frame holds the exchange and
  its outcomes; copying it per step costs more than a task per step.
  No.

## Recommendation

Option A, in this order:

1. The watchdog and the arming in `run_step_ready/6`, with the flag that
   says the process is disposable; the test run's guarded task and the
   preview's async task set it, so the runner's own tests can exercise
   the kill without a codec.
2. HTTP/2: monitor the decision task; a `:DOWN` with the watchdog's
   message answers the stream naming the step.
3. HTTP/1.1: the request decision in a task with a monitor and the bound
   as the wait, so a kill never drops a connection and HTTP/1.1 gets the
   bound.
4. HTTP/1.1: the response head phase, On error for an upstream failure
   and the held body's phase in tasks the same way. The connection
   process only waits, so this is small.
5. HTTP/2: the response head phase in a task per stream, with the
   holder's events for that stream queued and replayed, the answer path
   for a decision that replaces the response, and the body phase of a
   buffered response in a task. The largest step; it can land as its own
   commit on the same branch, after the rest is green.
6. Docs: the internals chapter's "Time" section and its
   `h2-pending-decision` section (which gains the response-side queue),
   the user guide's "Timeouts and the deadline", the SDK moduledoc's
   Trust paragraph, the editor's Timeout field, the MCP pipeline guide's
   line on timeouts.

Steps 1 to 4 make every phase on HTTP/1.1 and the request side on HTTP/2
enforced; until step 5 lands, the HTTP/2 response side is the one place
the guide has to call unenforced, so the user-guide text is written
once, after step 5.

Why A over B: the cost lands where it is paid. A pipeline of five core
steps pays about 1 µs for enforcement under A and about 70 µs under B,
on every request, through a single supervisor process, for steps that
never overrun. Why A over C: the user's reading is right; a timeout that
is shown and recorded has to stop the step. Why the semantic change is
acceptable: an inline step that overruns its timeout today is already a
failed step with its result discarded; what changes is that a slow step
no longer completes its work before being declared failed, and that a
`continue` policy cannot rescue it. A step whose work may legitimately
take a while has a timeout field for that reason, and Script, Call,
Request and For each keep their cleaner stop.

Why the response side is in scope (decided 2026-11-02): a Timeout field
that stops a step in the request phase and only measures it in the
response phase is the half-truth this change exists to remove, and the
mechanism is the same on both sides; what differs is only where the
phase is started and what has to queue behind it on HTTP/2. The
streaming filters stay unbounded: they never had a timeout, and a filter
runs per chunk inside the codec's send path.

## Decisions only the user can make

1. **The semantic of an overrunning inline step.** A kills the decision:
   the request fails with `timeout` naming the step, and the step's
   policy, `try` and On error do not run (D5 can bring them back later
   for the no-side-effect case). B keeps today's semantics at 9× the
   per-step cost. These are the two real choices; the recommendation is
   A.
2. **The status of the failure: decided by the existing rule** (found
   while building, 2026-11-02). `Pipelines.ErrorAnswer.status/1` answers
   502 for every `timeout` error that is not raised on purpose, whatever
   status the error carries (a Request step's 504 is the status of its
   call's failure, not of the answer), and the HTTP/2 decision bound
   answers 502 too. A killed step answers 502 like any failed step.
3. **Whether HTTP/1.1 moves its decision into a task.** Required for A
   (a kill must not take the connection); about 6 µs per request, not
   measured end to end. It also gives HTTP/1.1 the decision bound.
4. **The response side: decided, in scope** (2026-11-02). What is left to
   decide is whether the HTTP/2 response-side queue (step 5) lands in
   the same PR as the rest or in a second one on the same branch; the
   recommendation is the same PR, with the guide's text written once.
5. **The editor's Timeout field.** Today it shows only for `stoppable?`
   plugins. Under A every step is stopped, so the field should show on
   every step, and `stoppable?/1` either goes or is redefined as "stops
   itself cleanly and keeps its policy" (Script, Call, For each,
   Request), which the user guide would then explain. The SDK contract
   test for `stoppable?/1` stays either way.
6. **The HTTP/2 inline fallback** past 32 pending decisions: leave it
   unenforced, raise the cap, or queue the stream until a slot frees.
7. **The release note.** Pipelines that today complete a slow step under
   `continue` will start failing those requests at the step's timeout;
   a Set or Validate step that regularly takes longer than its timeout
   has been failing silently all along (recorded `timeout`, result
   discarded) and will now stop the request. The repository has no
   changelog file; `docs/design/USER_PLUGINS_DESIGN.md` asks for "a changelog
   line" for provisional SDK changes, so where that line lives is the
   user's to say. The user guide page gets the new text and a bumped
   `verified:` marker.

## What was measured, and what was not

Measured: the primitives and the synthetic decisions in the table above,
in a bare VM on this Mac. Not measured: the end-to-end cost of an
HTTP/1.1 request with the decision in a task (the load-test harness can
give it against a dev server); `Alternera.TaskSupervisor` under
concurrent load (every task on the node is a call into it); the size of
a real `build_pipeline_request/2` map and of a real decision's result
(a synthetic 25-header map stood in); whether any shipped core plugin
can in fact run unbounded on ordinary input (only `Plugins.Request`
uses a regex, on its own settings; the others decode and walk bodies
the hold already caps, and no deeper check was made). Compile status:
the tree compiles clean at d78279bca after relinking the worktree's
`_build` priv symlinks.

## What was built (2026-11-02)

Option A, with these decisions taken while building:

- **The watchdog** is `Pipelines.StepWatchdog`, one process per node
  under the application supervisor after `Script.Reaper`, owning the ETS
  table `:alternera_pipelines_step_watchdog`. `Runner.invoke/4` sends an
  inline step through `invoke_watched/4`, which arms it (an ETS row and
  a BIF timer at `time_left_ms`) and disarms it in an `after`. A fired
  timer takes the row; a row still there means the step is running: the
  watchdog writes a verdict under the pid, logs and kills. The verdict is
  read once by whoever monitors the process (`verdict/1`); unread
  verdicts are swept after a minute. The table is the watchdog's own: a
  restart loses the armed steps to the decision bound.
- **Who may be killed** is a process-dictionary mark (`enable/0`),
  carried into every codec task by `PipelineHook.decision_pdict_entries/0`
  and set by the pipeline test run's guarded task and the editor's
  background preview and step Run tasks. A `stoppable?` plugin (Script,
  Call, For each, Request) is never armed.
- **The seam** gained `stopped_decision/2`, `decision_failed/3`,
  `stopped_phase/2` and `phase_failed/3` (`Proxy.Interceptors.PipelineHook`,
  implemented by `Pipelines.ProxyHook`), so the codecs never name the
  watchdog or the runner. A killed request decision becomes a request
  with the fail-closed stop in `pipeline_result`, as the evaluator's
  compiled failure already does, and a killed response-side phase
  becomes the exchange with that stop: both are served through the paths
  a pipeline's own failure takes, so the answer is recorded as one.
- **The status is 502**, by the existing rule (decision 2 above).
- **The stop is a `:kill`.** No `after` or `rescue` in the step runs,
  and a process linked to the decision process without trapping exits
  dies with it (a Request step's call handler, on purpose; the Script
  sandbox is monitored and reaped instead). A plugin that holds
  something outside the exchange keeps it in a process it monitors; the
  SDK's Trust section says so. The decision bound (`PhaseTask.bound_ms/0`)
  is the net when the watchdog is down.
- **HTTP/2** monitors its decision task; `decision_down/4` answers the
  stream on a `:DOWN` (a verdict, or `crashed` without one) and replays
  the queue as a reply would.
- **HTTP/1.1** runs the request decision in a task and waits
  (`decide_in_task/2`), as recommended. (Since then the task is one
  process the connection keeps for all its phases, `PhaseTask.kept/2`;
  the internals guide has the detail.)
- **The response side on both doors** runs each phase in a task the
  codec *waits for* (`Streaming.PhaseTask.phase/4`): the response head's
  steps, a held request or response body's steps, and On error for an
  upstream failure. This departs from the plan above, which had the
  HTTP/2 response head phase as a task the loop does not wait for, with
  the holder's events queued and replayed. Waiting enforces the timeout
  on every phase with the same semantics on both doors and is about
  sixty lines; the queue is a change of PR #576's size (a pending
  response per stream, the holder's DATA, trailers and resets queued
  with the upstream window withheld, the renewal hold and the spy
  buffer interleaved with it) that buys concurrency across streams
  during a response phase, which the loop did not have before either.
  It stayed a follow-up, built on 2026-11-03 (below).
  An On error stopped at a step's timeout answers nothing, and the
  proxy's own answer to the upstream failure stands.
- **The editor** shows Timeout (ms) on every step; `stoppable?/1` now
  means "stops itself and keeps its policy", which the SDK doc, the
  catalogue and the MCP guide say.
- **Not armed:** a preview that runs in the editor's own process (a
  small exchange), where an overrun is still discarded after the fact;
  the HTTP/2 inline fallback past 32 pending decisions (decision 6,
  left as it was); streaming filters.
- **Tests:** `test/alternera/pipelines/step_watchdog_test.exs`
  (the runner under a disposable process), the HTTP/2
  `h2_pending_decision_test.exs` (request and response steps killed,
  the connection living on) and the new
  `h1_step_timeout_test.exs` (the same on HTTP/1.1); the editor test
  that pinned the Timeout field's visibility now asserts every step
  has one.
- **Docs:** the internals guide's "Time" section and
  `h2-pending-decision`, the boot chapter's supervisor list, the user
  guide's "Timeouts and the deadline" (with the release note's
  substance), the SDK moduledoc's Trust and callbacks text.

Measured again after building, in the same bare VM with the watchdog
process running: a 3-step decision 4.7 µs in a process that may not be
killed (nothing armed), 5.5 µs in one that may (armed and disarmed per
step), about 0.25 µs per step. Not measured: the end-to-end HTTP/1.1
cost of the decision task under load.

## Metrics and system tests (2026-11-03)

- **The metric:** each per-pipeline metrics row counts the pipeline's
  steps that ran past their timeouts, per step, plugin, phase and how
  the step was stopped (`step_timeouts` on `pipeline_metric_snapshots`).
  A kill is reported by the codec that serves its failure
  (`[:alternera, :pipelines, :step, :killed]`, from
  `Pipelines.ProxyHook`), since the killed step's outcome is gone. A
  step that stopped itself is counted from its recorded outcome on the
  exchange event. The Metrics tab shows a **Timeouts** column in its
  **Per pipeline** table and a **Step timeouts** table under it. Only
  proxy traffic counts: a test run or a preview is not.
- **System tests:** `system_test/pipeline_step_timeout_test.exs` runs
  in every door, evaluation mode and HTTP/1.1, h2c and HTTP/2. It kills
  a Validate step in each section, before, implementation and after:
  its schema's backtracking `pattern` over many near-matches takes
  seconds against a 300 ms timeout. It also lets a spinning Script step
  stop itself in each section. It asserts the 502 with `timeout` naming
  the step, the recorded outcome, and the step's line in the live
  node's metrics.

## The HTTP/2 response phases out of the loop (2026-11-03)

The follow-up named above. The HTTP/2 codec starts the response head's
steps, a buffered response body's steps and On error after promotion in
a task it does not wait for (`H2HolderCodec.start_phase/6`, on
`Streaming.PhaseTask.start/1`, which now splits `run/2` into a start, a
stop and `settle/3`), and keeps serving the connection's other streams.
The stream's entry carries `pending_phase` (the task, a timer at
`PhaseTask.bound_ms/0`, what to do with the answer), and the stream's
upstream events queue behind it in order and are replayed through the
gates they were taken at when the task answers, dies or passes the
bound. Decisions taken while building:

- **Where events queue.** A holder's events queue before their length is
  counted (`handle_holder_stream_event/3`), so a malformed response is
  found in the order it was before; a bridge translator's at
  `handle_translator_event/3`; the events a token renewal lets go at
  `dispatch_to_inbound/3`. The request side's acknowledgements
  (`data_sent`, the translator's `ack_recv`) and flow signals pass.
- **A holder that closes** while a stream's phase is pending closes the
  stream after what the upstream sent before it (`after_phase/3`), so
  the client gets the head and then the reset, as before. Found by
  `h2_response_cache_streaming_test.exs`, which reset before the head.
- **Flow control.** Queued DATA is not acknowledged to the holder, so
  the stream's receive window (at most 4 MiB) bounds the queue with no
  new accounting; a bridge translator is paused counting the queue with
  the send queue.
- **The cap.** `@max_pending_phases` (32) per connection; past it a
  phase is waited for as before, so the fallback is still enforced (the
  request side's fallback past 32 decisions is inline and is not).
- **No task where no step runs.** A matched pipeline with no response
  step (`PipelineHook.needs_phase?/2`) runs the head through
  `ResponsePipelineTransforms.apply_recorded/4` in the loop, which
  starts no task; PR #582 started one for every response with a matched
  pipeline.
- **The idle timeout** no longer closes a connection while a decision, a
  mock or a phase is pending in its task: a loop that waits receives
  nothing, and the 30 s default would have closed a connection whose
  only stream was in a slow step. The request decision had the same gap
  since PR #576.
- **Still waited for** at the time: a held request body's steps, the
  two On error calls outside `after_promotion_failure/6` (an upstream
  stream that could not be opened, which has no stream entry to queue on
  yet, and a bridge pool at capacity, answered 503 by its own path), and
  every phase past the cap. The next section moves the first three.

Tests: `h2_pending_decision_test.exs` gained the response-side cases (a
stream whose head or body steps wait does not hold the next one, the
body queued meanwhile follows whole, a reset while they wait, a body
step killed at its timeout, steps past the idle timeout); the three
concurrency cases fail with the cap set to 0, which forces the old
waiting path.

## The HTTP/2 request phases before the dial (2026-11-04)

The codec's loop also ran the request side's work between the decision
and the dial. That work moves to tasks the loop does not wait for, on
the same `start_phase/7`:

- **The pipelines on a held body.** A body condition holds the stream to
  END_STREAM, and the pipelines then ran again in the codec's own
  process (`pipelines_with_body/5`): no task, so the watchdog could not
  kill a step there and a slow one held every stream. They now run in a
  task (`apply_pipelines_to_held_stream/5`), and a pass that ends without
  an answer is answered as the decision is (`settle_request_pass/4`),
  which is why `start_phase/7` takes a `settle:` option.
- **The pipelines on a body that cannot be held** (no `content-length`,
  over the cap) ran in the loop right after the decision. The decision's
  task runs them itself (`decide_stream/5`).
- **A held body's request steps** (`rewrite_held_request_body/5`). The
  held-bytes claim, released when the flush returned, is released in the
  continuation, once the steps are done; a stream released meanwhile
  gives it back with its other claims.
- **On error for a dial that failed.** The stream has no entry before
  promotion, so it takes one with no upstream for the wait
  (`enter_answer_wait/4`): a reset releases it and records the request,
  and the body the client still sends is credited and dropped.
- **On error for a bridge pool at capacity** (`start_on_error/6`,
  replacing `on_error_stop/5`). Its translator exits while the phase
  runs, so a phase an upstream's end started is marked `ends_upstream?`
  and its stream is not reported as a lost notification;
  `after_promotion_failure/6` takes the same mark.
- **The response steps on a mock's or a pipeline's answer**
  (`MockResponseSteps.apply/4`). `serve_mock_stream/7` is split: it starts
  the steps in a phase task when an applied pipeline has response or
  response-body steps (`answer_steps?/2`), the stream waiting in the same
  entry as a failed dial (`enter_answer_wait/4`), and
  `send_local_answer/5` sends what they return. A client's END_STREAM
  that arrives meanwhile is read back when the wait ends. The move broke
  a paced answer (a cache hit's file body): a WINDOW_UPDATE the client
  sent during the wait was stored as the stream's whole send window and
  `pace_answer/4` then overwrote it with the initial window, so the
  credit was lost and the answer stalled; it now adds the initial window
  to what is there.

Left in the loop: the pipelines on a held body that went over its hold
while the client still sends it (`do_flush_deferred_overcap/4`, now in a
task the loop waits for, so the watchdog can kill a step there); the
walk without the body of a stream over its hold (`BodyRewrite.unheld/5`,
`refused/5`), which still runs in the codec's process.

Tests: `h2_pending_decision_test.exs` gained a held body whose pipelines
wait, a body that cannot be held, a held body's steps that wait and one
killed at its timeout, and On error for a failed dial with a reset while
it runs; and a mock whose answer's response steps wait, one past its
timeout and a reset while they run. Those that test the wait itself fail
with the cap set to 0 (the timeout ones pass either way, since a waited
step is killed too); the unheld body's fails with its pass moved back to
the loop. The test's
`Sleeper` returned `{:ok, message, %{}}` from its head callbacks, which
is not a step result and only passed under `policy: :continue`; it
returns `{:cont, message}` now.

## Steps that promise to return in time (2027-01-01)

Handing each HTTP/1.1 phase to the kept phase process costs about 27 µs of
CPU, which for a pipeline of a few small steps is most of what the phase
costs. A plugin can now promise that its steps return in time (`inline:
true`), and a phase made only of such steps runs in the connection's own
process, where the watchdog is not armed and a broken promise holds that
client's connection. Every other phase is enforced as above, and a step
that made no promise is stopped even when an inline phase reaches it. The
promise is opt-in so that a plugin whose author says nothing is always
stopped. The mechanism is described in the internals guide, "Where a
phase runs on HTTP/1.1".
