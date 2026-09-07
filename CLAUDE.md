
This is a web application written using the Phoenix web framework.

# ⚠️ CRITICAL RULES - READ FIRST ⚠️

## 🚫 NEVER COMMIT AUTOMATICALLY 🚫
**ABSOLUTE RULE: NEVER, EVER commit changes unless EXPLICITLY asked by the user!**

This means:
- ❌ DO NOT commit after making changes
- ❌ DO NOT commit after fixing bugs
- ❌ DO NOT commit after completing tasks
- ❌ DO NOT commit "to save progress"
- ✅ ONLY commit when the user says: "commit", "commit this", "git commit", "make a commit", etc.

**If you commit without explicit permission, you are violating a critical rule.**

## 🚫 NEVER REVERT WITHOUT PERMISSION 🚫
**ABSOLUTE RULE: NEVER, EVER revert changes unless EXPLICITLY asked by the user!**

This means:
- ❌ DO NOT revert changes because you think they didn't work
- ❌ DO NOT revert changes because tests failed
- ❌ DO NOT revert changes because of performance issues
- ❌ DO NOT undo work without explicit permission
- ✅ ONLY revert when the user says: "revert", "undo", "rollback", etc.

**If you revert without explicit permission, you are violating a critical rule.**

## 🚫 NEVER PUSH WITHOUT PERMISSION 🚫
**ABSOLUTE RULE: NEVER, EVER push to a remote repository unless EXPLICITLY asked by the user!**

This means:
- ❌ DO NOT push after committing
- ❌ DO NOT push as part of creating a PR (let the user push)
- ❌ DO NOT push "to sync" or "to update the remote"
- ✅ ONLY push when the user says: "push", "push this", "git push", etc.

**If you push without explicit permission, you are violating a critical rule.**

## 🛠️ MUST RUN `mix format` BEFORE EVERY COMMIT 🛠️
**ABSOLUTE RULE: When the user asks to commit, the FIRST thing you do — before `git add`, before `git status`, before anything else — is run `mix format` on the WHOLE TREE (no path arguments).**

This means:
- ✅ Run `mix format` (no arguments) the moment "commit" is requested
- ✅ Then stage, then commit — formatter changes go INTO the same commit
- ✅ Treat formatter drift as a fix, not as "unrelated noise" — silence is the goal
- ❌ DO NOT ask the user "should I include the format changes" — just include them
- ❌ DO NOT skip format because "the drift is pre-existing" — fix it
- ❌ DO NOT only format your own files and leave other drift untouched — format the whole tree
- ❌ DO NOT report "ready to commit" while `mix format --check-formatted` would fail
- ❌ DO NOT propose splitting format into a separate commit — fold it in

**The whole point of having a formatter is that nobody ever has to think about it. If you keep flagging format drift at commit time, you are wasting the user's attention. Just run the formatter.**

**If you commit without running `mix format` first, you are violating a critical rule.**

## Project guidelines

- Use `mix precommit` alias when you are done with all changes and fix any pending issues

### Recompiling after code changes

**DO NOT use `recompile()` via project_eval** - the timeout doesn't work and it hangs.

Instead, use one of these methods:

1. **For specific module changes** - use `r(ModuleName)` via project_eval (~86ms, fast):
   ```
   mcp__tidewave__project_eval(code: "r(ReactiveProxy.Proxy.HttpProxyServer)")
   ```

2. **For multiple modules** - use `r/1` with a list:
   ```
   mcp__tidewave__project_eval(code: "r([Module1, Module2])")
   ```

3. **For general recompilation** - use Bash (reliable timeout):
   ```
   Bash: mix compile
   ```
### Phoenix v1.8 guidelines

- **Always** begin your LiveView templates with `<Layouts.app flash={@flash} ...>` which wraps all inner content
- The `MyAppWeb.Layouts` module is aliased in the `my_app_web.ex` file, so you can use it without needing to alias it again
- Anytime you run into errors with no `current_scope` assign:
  - You failed to follow the Authenticated Routes guidelines, or you failed to pass `current_scope` to `<Layouts.app>`
  - **Always** fix the `current_scope` error by moving your routes to the proper `live_session` and ensure you pass `current_scope` as needed
- Phoenix v1.8 moved the `<.flash_group>` component to the `Layouts` module. You are **forbidden** from calling `<.flash_group>` outside of the `layouts.ex` module
- Out of the box, `core_components.ex` imports an `<.icon name="hero-x-mark" class="w-5 h-5"/>` component for for hero icons. **Always** use the `<.icon>` component for icons, **never** use `Heroicons` modules or similar
- **Always** use the imported `<.input>` component for form inputs from `core_components.ex` when available. `<.input>` is imported and using it will will save steps and prevent errors
- If you override the default input classes (`<.input class="myclass px-2 py-1 rounded-lg">)`) class with your own values, no default classes are inherited, so your
custom classes must fully style the input

<!-- usage-rules-start -->
<!-- usage-rules-header -->
# Usage Rules

**IMPORTANT**: Consult these usage rules early and often when working with the packages listed below. 
Before attempting to use any of these packages or to discover if you should use them, review their 
usage rules to understand the correct patterns, conventions, and best practices.
<!-- usage-rules-header-end -->

# Commit Guidelines (WHEN EXPLICITLY ASKED TO COMMIT)
**REMINDER: Only follow these guidelines AFTER the user explicitly asks you to commit!**

Use a short commit message. If there is a bug or an optimization done you can include a little longer description in the body of the commit message.

DO NOT:
  - Add emoji 🤖 to commits
  - Add "Generated with Claude Code" lines
  - Add Co-Authored-By lines

## Good commit example:
  git commit -m "Fix SSL certificate handling using file paths"


## Formatting Guidelines
- DO NOT run `mix format` automatically after every change (it pollutes the diff while you're still iterating)
- ONLY run `mix format` when:
  1. Explicitly asked by the user
  2. Before committing changes — see the "MUST RUN `mix format` BEFORE EVERY COMMIT" critical rule above
- The pre-commit `mix format` is **non-negotiable** and **whole-tree** (no path arguments). Do not negotiate this with the user; do not propose splitting the formatting into a separate commit; do not flag pre-existing drift as "out of scope". Just run `mix format`, then `mix precommit`, then commit. Format changes go into the same commit as the work.

# Development Guidelines
* You are allowed to run `mix compile` when needed (e.g., to verify changes compile correctly). Avoid `mix compile --force` unless necessary for a clean rebuild.
* **Elixir style & idioms:** see `docs/ELIXIR_CODING_GUIDELINES.md` for project guidance on no-silent-errors/logging, tagged tuples vs. let-it-crash, when to use `with` vs `case`, pipe usage, assertive pattern matching, and the process dictionary.

## ⚠️ CRITICAL: Error Logging Requirements ⚠️

**ABSOLUTE RULE: EVERY error MUST be logged. NEVER silently swallow errors.**

### Required Error Logging
**ALWAYS log errors with `Logger.error/1` or `Logger.warning/1` before handling them.** This includes:

1. **Ash Framework Operations:**
   - All Ash.create, Ash.update, Ash.destroy, Ash.read, Ash.get errors
   - All Ash bulk operations (bulk_create, bulk_update, bulk_destroy)
   - All Ash query errors

2. **Ecto Operations:**
   - All Repo.insert, Repo.update, Repo.delete errors
   - All changeset validation errors
   - All database connection errors

3. **File I/O Operations:**
   - File.read, File.write, File.rm, File.mkdir_p errors
   - Any file system operation that can fail

4. **LiveView Event Handlers:**
   - All `handle_event` functions that match on `{:error, error}`
   - User-facing operations that fail

5. **External API Calls:**
   - HTTP client errors
   - Third-party service failures

### Error Logging Pattern
```elixir
# ✅ CORRECT - Always log before handling
{:error, error} ->
  Logger.error("Failed to update record #{id}: #{inspect(error)}")
  notify_error(socket, "Failed to update record")
  {:noreply, socket}

# ❌ WRONG - Never swallow errors silently
{:error, _} ->
  notify_error(socket, "Failed to update record")
  {:noreply, socket}
```

**IMPORTANT:** Always check `logs/error.log` when making changes and when troubleshooting. Do this before asking for help.

* The developer will start and stop the Phoenix server using `mix phx.server` or `iex -S mix phx.server`
* You can find logs in the `logs` directory, such as `logs/debug.log` (Level Debug) and `logs/<app-name>.log` (Level Info) and `logs/error.log` (Level Error)

## Ash Framework Guidelines
* **IMPORTANT:** When working with Ash resources, queries, changesets, or any Ash-related functionality, **always** use the specialized Ash agent via the Task tool
* The Ash agent has comprehensive knowledge of Ash patterns, best practices, and common pitfalls
* Use the Ash agent for tasks like creating resources, defining attributes/relationships, working with policies, implementing calculations, or debugging Ash-related issues
* **CRITICAL: Database Migrations with Ash**
  - **NEVER** use `mix ecto.gen.migration` for Ash resources
  - **ALWAYS** use `mix ash.codegen initial_migration` to generate migrations for Ash resources
  - After modifying an Ash resource schema, use `mix ash.codegen initial_migration` to generate the proper migration
  - This ensures migrations are properly synchronized with Ash resource definitions

## LiveView Guidelines
* **IMPORTANT:** When working with Phoenix LiveView modules, templates, forms, streams, or any LiveView-related functionality, **always** use the specialized LiveView expert agent via the Task tool
* The LiveView agent has deep knowledge of HEEx syntax, form patterns, stream operations, testing, and common pitfalls
* Use the LiveView agent for tasks like creating LiveViews, fixing template issues, implementing real-time features, handling forms, or debugging LiveView-related problems
* The agent configuration is available at `.claude/agents/liveview-expert.md`

### StreamBuffer for High-Frequency Updates

- **IMPORTANT**: For high-frequency LiveView updates (HTTP exchanges, WebSocket messages, SSL errors, rule executions, passthrough stats), use `ReactiveProxy.StreamBuffer` instead of direct PubSub subscriptions
- StreamBuffer batches messages every 100-1000ms (configurable per stream) to prevent LiveView process mailbox overflow
- This reduces message processing by 98%+ under high load (1000+ msg/sec)

**Producers** (broadcasters) use StreamBuffer:
```elixir
# OLD (direct PubSub - avoid for high-frequency streams):
Phoenix.PubSub.broadcast(ReactiveProxy.PubSub, topic, {:new_request, request})

# NEW (via StreamBuffer):
ReactiveProxy.StreamBuffer.add_message(:http_exchanges, {:new_request, request})
```

**Consumers** (LiveViews) subscribe to batched messages:
```elixir
# In mount/3:
ReactiveProxy.StreamBuffer.subscribe(
  [:http_exchanges, :websocket_messages],
  self(),
  active_tab: socket.assigns.active_tab
)

# Handle batched messages:
def handle_info({:stream_batch, stream_type, batch}, socket) do
  socket = Enum.reduce(batch.messages, socket, fn message, acc ->
    process_message(acc, stream_type, message)
  end)
  {:noreply, socket}
end

# Cleanup on unmount:
def terminate(_reason, socket) do
  if connected?(socket) do
    ReactiveProxy.StreamBuffer.unsubscribe(self())
  end
  :ok
end
```

**Key Points**:
- Batch format: `{:stream_batch, stream_type, %{messages: [...], count: N, timestamp: ..., dropped: N}}`
- Tab-aware: Use `update_active_streams/2` when switching tabs
- Pause-aware: Use `update_pause_state/3` for pause/resume
- Graceful degradation: Messages dropped when buffer full (better than crash)
- See the "Live views and the stream buffer" section of
  `docs/internals/chapters/observability.adoc` for the architecture

* All test scripts should be placed in the `scripts` directory, such as `scripts/test.sh`
* All docs should be placed in the `docs` directory, such as `docs/METRICS.md`

## Internals guide (`docs/internals/`)

`docs/internals/` is the AsciiDoc developer guide (one chapter per subsystem
under `chapters/`, Mermaid diagrams inline, committed SVGs under
`chapters/images/`). It was audited line by line against the code and
**must stay that way**: when a change alters a mechanism the guide
describes (a default, a timeout, a limit, a port, a queue, a status code, an
evaluation order, a cache, a supervisor child, a module's role), update the
chapter in the same change. The guide describes what the code does, not
what the spec says; verify against `lib/` and `config/`, never against
`specs/` or this file.

- Prose: concrete, present tense, mechanism and reasons; no marketing, no
  status reports. A real code bug goes into a task chip, and the guide
  documents the current behaviour honestly in the meantime.
- Numbers, module names and config keys must match the code literally.
- A wrapped line that starts with a number can become a list item; rewrap.
- Render check before committing a docs change (the `rouge` gem warning is
  pre-existing noise, anything else is yours):
  `ASDF_RUBY_VERSION=3.4.3 asciidoctor -o /dev/null --failure-level=WARN docs/internals/index.adoc`
- Diagrams: edit the Mermaid block in the chapter, then run
  `scripts/build_internals_docs.sh` (needs `mmdc`) and commit the
  regenerated SVG with the chapter. The script re-renders every diagram;
  restore the SVGs whose source did not change so the diff carries no
  renderer noise.
- Never run `.specify/scripts/bash/update-agent-context.sh`; it empties
  this file.

## Connecting to Running Instance
When the Phoenix server is started with `iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server`, you can connect to it remotely and run commands:

```bash
# Run a command via RPC
elixir --name debug@127.0.0.1 --cookie reactive_proxy_secret -e ':rpc.call(:"reactive_proxy@127.0.0.1", ModuleName, :function_name, [args])'

# Example: Clear the certificate cache
elixir --name debug@127.0.0.1 --cookie reactive_proxy_secret -e ':rpc.call(:"reactive_proxy@127.0.0.1", ReactiveProxy.SSL.CertificateManager, :clear_cache, [])'
```

This is useful for running maintenance commands or debugging without restarting the server.

## Spec-Kit Workflow

This project uses spec-kit for structured feature development. Spec-kit provides a systematic approach to feature specification, planning, and task management.

### Feature Development Process
1. **Specify**: Create feature specification using `/specify` command or `.specify/scripts/bash/create-new-feature.sh`
2. **Plan**: Generate implementation plan using `/plan` command
3. **Tasks**: Create actionable tasks using `/tasks` command
4. **Implement**: Execute tasks following TDD principles

### Current Feature
Active feature branch and specifications are tracked in `specs/[feature-number]-[feature-name]/`
Use `.specify/scripts/bash/setup-plan.sh --json` to check current feature context.

**037-serialize (rider on 037)** — ONE Observatory run executes at a time,
whatever its type. ⚠️ Oban does not give this for free: manual triggers are
pinned to `observatory_instance_<id>` while scheduled runs ride the shared
`:observatory` queue, so per-queue `limit: 1` does NOT keep the two apart. The
gate is `TestWorker.queue_gate/1`: another run `:running` ⇒ `{:snooze, 15}`,
the run stays `:pending` and is stamped `config["queued"]`; a run finished or
ABORTED while queued ⇒ `:ok` (never resurrect it). ⚠️ The marker is
load-bearing for `StuckRunCleanupWorker`, whose 5-minute pending timeout would
otherwise fail exactly the runs the queue is working through — the exemption is
narrow (only while something is actually `:running`, else a "queued" run is
stuck after all). The running-run check fails OPEN in the worker (a DB hiccup
must not wedge the queue) and fails SAFE in the janitor (do not kill what might
be queued).

**037-kill (rider on 037) — PRE-EXISTING DEFECT, the abort's teeth** — runner
processes were NEVER killed: not on abort, not on the exit sentinel, not on the
70-minute timeout. Two bugs at once in `TestWorker.kill_port_process/1`.
⚠️ (1) `System.cmd("kill", …)` needs a `kill` BINARY; the app image ships it
only as a SHELL BUILTIN, so every call failed `:enoent` (63 times in one day's
log) and the code logged a warning and carried on. Signals now go through
`/bin/sh -c "kill …"`. ⚠️ (2) `setsid --wait` FORKS: the port's `os_pid` is the
WAITER, and the runner is the child in a session/process group of its own — so
signalling `-os_pid` hit a group the runner is not in (observed: `kill` returns
0 and the child lives on). New `Observatory.ProcessTree` reads the real groups
from `/proc` (⚠️ `/proc/<pid>/stat` cannot be split on whitespace — `comm` may
contain spaces and brackets; skip to the LAST `)`), and NEVER returns our own
pgid (a child that did not call setsid shares the BEAM's group — signalling it
would kill the app). ⚠️ Liveness is `ProcessTree.alive?/1`, which treats a
ZOMBIE as dead: /proc outlives an unreaped process, so an existence check
reports a killed runner as still running. Pinned by tests against real
`setsid` children.

**037-stale-rows (rider on 037)** — ⚠️ the live-update path IGNORED a run that
stopped passing the list's filters instead of REMOVING it, so a row could sit
on screen with dead content. It bit the load batch parent, which is shown only
while `:pending`: the moment it started, the stale "pending" row stayed under
the children it had already spawned. `handle_info({:run_started|:run_completed,
…})` now `stream_delete`s a run that no longer passes.

**037-batch-abort (rider on 037)** — aborting one run of a BATCH (multi-suite
conformance, download "both", LOAD protocol×payload sweep) stops the WHOLE
batch:
`TestWorker.batch_aborted?/2` gates each follow-on, so the operator no longer
has to abort every remaining leg as the loop creates them. ⚠️ CANCELLED stops
the batch; FAILED does NOT (the remaining legs are independent evidence).
⚠️ LOAD needed three more things: the batch PARENT is now STARTED (it sat
`:pending` for the whole sweep, so it was invisible, exempt from nothing, and
NOT what "abort the running load test" resolved to — the abort hit one child
while the parent moved to the next protocol); the combination loop checks
`batch_aborted?` between combinations; and the child's streaming subscribes to
the PARENT's abort topic (`abort_run_ids`) so an abort kills the tier running
right now instead of waiting for it to finish. The abort clause matches ANY
subscribed run — subscriptions define relevance — and unsubscribes after each
streamed run so a stale message cannot kill the next one.
⚠️ `Observatory.instance_queue_limit/0` is 5, NOT 1, and the reason is not
throughput: the queue carries both the long `TestWorker` and the SHORT
`PullWorker` that CREATES the run row, so at limit 1 a trigger pressed during a
run left no row at all and the click looked like it did nothing. Runs are
serialized by the gate, not by the queue.

**037-abort (rider on 037)** — every Observatory run type can be ABORTED. The
tab's action row carries TWO buttons, each shown only when it has something to
act on: **Abort current** (`abort_current/3`, the one executing run) and
**Abort queued (n)** (`abort_queued/3`, the runs that have not started) —
deliberately separate, since clearing a queue and killing the run in flight are
different decisions and neither should do the other's job. A single run can also
be aborted from its detail page. New `Observatory.RunAbort.abort/3` +
`TestRun` status `:cancelled` and a `:cancel` action. ⚠️ Three things must be
hit or the run comes back: the ROW (`:cancelled`), the QUEUED JOBS (matched by
`args->>run_id`, so a job merely waiting behind it is untouched) and the
RUNNING WORKER (PubSub topic `observatory:abort:<run_id>`, which the worker
subscribes to in `run_command_streaming/3` — it is blocked in the
output-collection `receive`, so the message lands there and it kills the
process group; exit status `130`). ⚠️ The load-bearing guard is in
`TestRun`'s `:complete` action: **a cancelled run stays cancelled**, because
the aborted worker unwinds a moment later and completes normally, which would
otherwise relabel the run failed/passed and erase the operator's decision.
`:cancelled` is NOT `:failed` — nothing errored. The reason names the operator
(⚠️ `user.email` is an `Ash.CiString`, so `is_binary/1` guards silently miss).

**037-observatory-download-runs** (T001–T034 DONE test-first; T035 quickstart
walk OPEN and user-gated. UNCOMMITTED on branch 037-observatory-download-runs)
— Maven large-file verification becomes the Observatory's FOURTH run type
(`:download`, beside system/load/conformance). **No migration:** counts ride
the existing `TestRun` integer columns, run-type figures ride
`config["download"]`, and only FAILING artifacts become `TestResult` rows
(`test_file` = repo-relative artifact path, `test_name` =
missing|unexpected|hash_mismatch, `error_message` = both hashes; a passing run
compares ~1200 artifacts and the count is the record). New pure modules under
`lib/reactive_proxy/download/`: `Verifier` (hashing, exclusions, comparison,
report map — promoted from the deleted `verify_downloads.exs`), `Settings`
(the two settings.xml documents), `MavenRunner` (orchestration + a PURE
`docker_args/1`), facade `ReactiveProxy.Download`. ⚠️ **Traps (all
load-bearing):** (1) Maven runs in a `maven:3-eclipse-temurin-21` SIDECAR —
the proxy image has no JDK — so `docker` is a hard prerequisite, `--user
<uid>:<gid>` keeps the repo trees off root, and that then REQUIRES a writable
home (`-Duser.home=/var/maven` + `MAVEN_CONFIG`) or Maven aborts. (2) A
loopback `PROXY_HOST` means the container itself inside a sibling container:
it is rewritten to `host.docker.internal` with `--add-host=…:host-gateway` on
Linux, and every `-v` source goes through `Conformance.docker_mount_path/1`
(DooD resolves sources on the HOST fs). (3) Identity is MINTED BASIC AUTH on
the LOAD tenant (`POST /api/test/tenants/:id/test-identities`), never source
IP — Maven cannot bind a source address, and the pre-037 suite required a
`127.0.0.1` tenant mapping that does not exist, so it could not run at all.
⚠️ Minting ROTATES the tenant's minted set, so a download run refuses to start
while a LOAD run is active (`Download.start_refusal/0`, consulted by both the
UI and MCP); no reciprocal guard on the load side by design. (4) ⚠️ The sidecar JVM must TRUST THE TENANT'S CA or the MITM handshake dies with
`certificate_unknown` and Maven blames a missing `dependency` plugin — the
runner fetches it from the NEW test endpoint `GET /api/test/tenants/:id/ca`
and `keytool`-imports it into a COPY of the JDK trust store (copy, not
replace: passthrough hosts serve real certs). Only the PROXIED leg gets it.
(5) `http1` maps
to tenant protocol `https` — Maven Central is HTTPS-only and a cleartext-only
tenant records zero exchanges. (6) The report's `status` ("completed"|"error")
is SEPARATE from `result` ("pass"|"fail"): a run with no baseline is an
`:error` run, never corruption — exit codes 0/1/2/3 carry the same split.
(7) `ScheduleWorker`'s AND `PullWorker`'s `@load_config_keys` needed `protocol` (SINGULAR — not
load's `protocols`), or every scheduled download run silently took the first
leg. (8) Remote targets ARE supported (unlike conformance): nothing dials back
to 127.0.0.1. Both protocols = two chained runs, and the second runs EVEN IF
the first failed. Surfaces: Downloads tab (own trigger + Files/Bytes/Overhead
columns, `download_components.ex` on the run page), MCP `run_download_test`,
`Schedule.test_type: :download`, Dockerfile runner bundle now copies
`download_test/`. Docs: `download_test/DOWNLOAD_TEST.md`,
`docs/OBSERVATORY_COMPILED_MODE.md`. Spec/plan/contracts:
`specs/037-observatory-download-runs/`.

**038-exchange-termination** (T001–T038 DONE test-first on branch
038-exchange-disposition, based on 53d08b70; T039 system test written, T040
precommit and T041 quickstart walk user-gated. UNCOMMITTED) — every
`http_exchanges` row says WHO ended it early (`termination`: client_aborted |
upstream_aborted | proxy_refused | proxy_error), WHERE (`termination_phase`:
request_body | awaiting_response_head | response_body) and WHY
(`termination_reason`, bounded vocabulary), plus `response_delivered_bytes` vs
`response_advertised_bytes`. ONE additive nullable migration
(`20260907061642`, TEST db only — the USER migrates dev).
⚠️ **THERE IS NO VALUE FOR "IT COMPLETED".** A completed exchange stores NULL,
the way HAProxy spells a normal session `--`. The earlier `:delivered` value
was dropped: nothing read it (every consumer already treated it and NULL
identically), and the proxy cannot observe delivery anyway — it knows it wrote
every byte and saw no error. `Termination.completed?/1` is `is_nil/1`.
`status_code` is the status line the client RECEIVED and is nil when nothing
was sent — never a fabricated 499.
⚠️ **Traps (all load-bearing):** (1) THE vocabulary and every classification
live in the pure `Streaming.Termination` (`classify/1` never raises; nil ⇒ nil
— that clause MUST precede the fallback or a completed exchange is stored
`:unclassified`; unknown term ⇒ `{:proxy_error, :unclassified}` + warning) and
are pinned by `termination_test.exs` — add a reason THERE, never at an emit
site. (2) `proxy_refused` (a deliberate, complete 400/403/413/503 or a
spec-mandated reset) is SEPARATE from `proxy_error` (a crash, an idle-timeout
give-up, `unclassified`) — a rate limit doing its job must not read as a proxy
bug; HAProxy draws the same line (`P` vs `I`). The chip colours follow:
refused is gray, error is red beside upstream_aborted.
(3) `ctx.failure?` is GONE from every codec: codecs pass
`termination: term` (+ optional `termination_phase:`, `undelivered_bytes:`) and
`Recording` derives the rest; absent OR explicitly-nil termination = completed,
and every present termination bypasses the rate-limit/manual-pause gate
(FR-007, user decision) — the gate is `if completed?(ctx), do: gate_admits?...`
and its polarity is load-bearing.
(4) `emit_failure_recording` synthesizes a head, which stamps
`first_byte_mono` — so those sites pass an explicit `termination_phase`
(`:awaiting_response_head` default, `:request_body` on the upload sites) or
Recording would read the synthesized head as a real one. (5) FR-006 root
cause: `recv_body/2` returned the bare inbound socket reason, identical to
an upstream `send_body_chunk` error ⇒ the client's drop was answered `502`;
it is now wrapped `{:inbound_recv_failed, r}`, `request_failure_status`
returns `:none` and `run_transaction` sends nothing. (6) H2 client
RST_STREAM: `remember_closed_sid/3` DELETES the `inbound_done_sids` mark,
so the RST handler reads `request_done?` BEFORE it and hands it to
`release_stream/3`, else every cancelled GET records `request_body`.
(7) H2 bytes: the codec captures response DATA before its flow-control
queue, so `response_body_size` is RECEIVED there; `release_stream` passes
`pending_send_bytes[sid]` as `undelivered_bytes` and Recording subtracts it
— on H1 and the H1→H2 bridge received == delivered. (8) The translator's
`response_status || 502` default now applies ONLY when it really wrote the
fallback 502 (`wrote_fallback_502?`); a client gone before the head records
nil, and `emit_bridge_recording` must not synthesize a head for a nil
status. (9) Consumers gate with `Termination.completed?/1` / `is_nil`:
PerformanceMetrics drops the latency sample (keeps the count) when meta
`completed?: false`; the timeline's three FILTER clauses are `? IS NULL`;
the similarity pool query; `Comparability.completed?/1` in the sweeper +
checker; `TestFromExchange.completed?/1` at all four creation surfaces incl.
`AutoMockCreator`'s in-memory view path. (10) The monitor's pulsing
"Pending" badge is ONLY `status_code nil AND termination nil`; nil status +
a termination ⇒ "No response" chip; the expanded-row spinner likewise.
(11) Test seeding: `HttpExchange`'s `:create` `accept` list carries the five
fields; reads need `TrafficQuery.all_history/2`; `for_create` needs
`tenant:` or the change's `context.tenant` is nil. UI: the filter is
**Termination** (All / Completed / Client aborted / Upstream aborted / Proxy
refused / Proxy error / Terminated (any)); URL param `termination`.
Operator doc: `docs/EXCHANGE_TERMINATION.md`. Spec/plan/contracts:
`specs/038-exchange-disposition/`.

**036-instance-health** (T001–T022 DONE test-first, 186 tests green across the
four affected suites; T023 quickstart walk OPEN and user-gated — needs the
USER to migrate dev and start the server. UNCOMMITTED on branch
036-instance-health) — three Metrics-tab graphs for the runtime itself:
`cpu`, `beam_memory`, `ports_processes` (picker 10→13, all three
installation-scoped). **No new process and no new table:** ONE additive
migration (`20260902182932`, 23 columns on `system_metric_snapshots`, applied
to the TEST db only) folded through the 033 gauge machinery. New pure module
`Telemetry.InstanceHealth` owns every read; `PerformanceMetrics` folds on the
ticks it already runs — the 500ms `:sample_queues` tick takes CPU/load/runtime
memory/counts, the 5s `:broadcast_pool_stats` tick takes the O(ports) socket
walk and assembles the live sample. ⚠️ **Traps (all load-bearing):**
(1) CPU is `:erlang.statistics(:scheduler_wall_time_all)` DIFFERENCED between
ticks, so the first tick after start/enable/reset only lays a baseline
(`scheduler_prev: nil` is set in all three) — hence every `cpu_*` and
`load_per_core_*` column is NULLABLE, and `gauge_avg_or_nil/gauge_max_or_nil`
join `gauge_min_or_nil`. A defaulted 0.0 would draw an idle node over exactly
the window nobody measured. (2) `:cpu_sup.util/0` is FORBIDDEN here — it
resets the window on read and `HealthCheck` owns that call; only `avg1/0`
(not reset-on-read) is used. (3) The live tile reads
`state.last_instance_sample` (raw latest readings), NEVER a gauge — a gauge's
max is the minute's peak, not the current value; `instance_health/0` and the
5s payload both return the SAME cached `instance_health_last`, so they cannot
disagree. (4) `memory_ceiling` is cgroup v2 `memory.max` → v1
`memory/memory.limit_in_bytes` → host total, with `"max"` and values ≥2^60
treated as no-limit; it is read FRESH inside `do_flush/1` (the cached copy is
for the tile), and the root is injectable so tests use a tmp dir. The Memory /
Window graph still shows HOST RAM — inside a container the two graphs disagree
and Runtime Memory is the one to trust. (5) The port count is NOT a connection
count; the tile shows sockets-per-connection with a fixed note, because a TLS
connection holds more than one port. (6) NO CEILING IS EVER CHARTED — the port limit,
the process limit and the memory ceiling are stored per minute but never
plotted (a ~1M process limit against ~900 processes, or a 32 GB ceiling against
a 344 MB heap, flattens every moving line); all three are rendered against
their own reading on the card. `ports_processes` splits axes (ports+sockets
left, processes right); `beam_memory` is four byte series on one axis.
(7) ⚠️ The CPU timeline plots the `_avg` columns, NOT `_max` — utilisation is
a rate whose level over a minute is the mean; the peak is whichever 500ms
sample caught a burst and drew a 35% spike over a minute that ran at 0.3%
(the queue series plot `_max` on purpose, for the opposite reason).
(8) ⚠️ An axis SHARED by several series needs `showAlways: true`, or hiding its
own series in the legend removes the ruler the other series are read against
(hiding "Normal" left Dirty CPU/IO measured against nothing; same for
Ports/Sockets).
(9) ⚠️ ApexCharts maps `yaxis` entries to series BY POSITION — a short array
leaves later series without an axis and the chart renders BLANK with
`Cannot read properties of undefined (reading 'push')`. `cpu` therefore ships
FOUR entries (three percent, two of them `show: false`, plus the opposite
load axis), and `ports_processes` three. Cross-node folds: CPU/load MAX
(a percentage does not add up), memory/counts/limits SUM. **Real pre-existing
defect fixed en route:** `push_provisional_bucket/2` did not check
`live_excluded`, so the 5s tick appended THIS node's live point to a chart
narrowed to another node — it now reads the same flag the full-load path does,
which also fixes the four 035 live-state graphs. Operator doc:
`docs/METRICS.md` (new "Instance health" section). Spec/plan/contract:
`specs/036-instance-health/`.

**035-metrics-history-graphs** (COMPLETE — T001–T032 DONE incl. both quickstart
walks; branch 035-metrics-history-graphs rebased onto main, no PR yet. Test and
dev DBs both migrated) — history + timeline graphs for the signals the
Metrics tab only ever showed live. Spec/plan/contracts:
`specs/035-metrics-history-graphs/` (`technical-design.md` has the file:line
anchors). **Storage:** ~25 additive columns, migration 20260830133953, NO new
tables — the 033 aggregator was already gauge-capable (`new_gauge/fold_gauge/
bump_gauge` → min/avg/max), so this rides it. `system_metric_snapshots` gains
queue-pressure gauges (inbound accept-worker mailbox, outbound H1 checkout
queue, outbound H2 active streams, db_main pool queue) + `h2_window_bytes_*`,
`memory_available_*`, `memory_total_bytes`, `stream_budget_reclaimed`;
`performance_metric_snapshots` gains `node` (nullable, NEVER backfilled) +
`pool_*` and `stream_budget_*` gauges. **Sampling: no new processes** — the
existing 500ms `:sample_queues` tick folds the node gauges (it already computed
them and threw them away into the 60s ring), and the 5s `:broadcast_pool_stats`
tick now samples + folds per-tenant gauges BEFORE the subscriber check, so
history no longer depends on someone having the tab open. **4 new graphs**
(picker 6→10): `queue_pressure`, `pools`, `stream_budget`, `memory_window`.
⚠️ **Traps (all fixed, all load-bearing):** (1) `empty_window?/1` needed a gauge
clause (`{_k, %{count: c}} -> c == 0`) — a gauge is a map, never `== 0`, so
without it EVERY tenant window reads non-empty and writes a row per tenant per
minute forever; all-zero tenant samples are also skipped for the same reason.
(2) Nullable mins (`stream_budget_min`, `h2_window_bytes_min`,
`memory_available_min`) — a defaulted 0 reads as "budget exhausted"/"no RAM";
`MemoryPressure.read_system_memory/0`'s pre-first-poll `{0,0}` sentinel is
SKIPPED, not folded. (3) `StreamBudget.total_reclaimed/0` is since-boot, so the
row stores a per-interval delta and `last_reclaimed` is seeded from the LIVE
counter in `init/1` (0 would make the first flush after every restart claim the
whole boot history); `do_flush/1` now returns a 4-tuple carrying it. (4) The
EVERY bucket formatter merges same-minute rows across nodes — sum for counts
and queues, nil-ignoring MIN for stream budget AND for memory/window (free RAM
does not add up across machines: the total is true of no node), max for the
initial-budget reference. Test gotcha: the metrics_tab seed helper derives the
row id from `snapshot_at`, so two nodes' rows for one minute COLLIDE on the PK
— merge tests pass plain maps. A **page-wide node picker**
(`metric_timeline_node`, "All nodes" default) sits in the FILTER PANEL beside
the time range and appears only when >1 node wrote rows in the window; it
narrows every timeline series AND every aggregated tile. Its node list is read
from the SYSTEM table (`PerformanceMetrics.list_nodes/1`), never from the rows
the selected graph loaded — a system row lands on every flush while a node
runs, `performance_metric_snapshots.node` is nullable and never backfilled, and
deriving it per-graph made a page-wide control appear and vanish as the operator
flipped graphs. ⚠️ The `:live` sections CANNOT follow the filter (node-local ETS
and registries), so they split three ways: the two provisional
current-minute sub-cards are SUPPRESSED under a foreign node — sharing
`live_excluded`, the same flag as the chart's `skip_provisional?`, so the two
can never disagree; Adaptive Systems / Pool Statistics / Pools by Host stay
RENDERED, amber-framed and badged `<node>, live — not filtered`, with values at
FULL contrast (dimming would assert "stale" about a reading that is neither);
everything aggregated is FILTERED. Every live badge names its node — behind a
load balancer a sticky cookie picks the backend, so "this instance" cannot be
acted on. A foreign node also forces `include_current: false`: the in-memory
window is this node's.

**034-critical-system-event** (ALL 30 tasks DONE test-first incl. two live
walks; COMMITTED fa7d4860 on branch 034-critical-system-event, PR #108 open)
— self-monitoring findings become operator
notifications. Rides `Accounts.Notification`'s already-present `:system`
category (was unused) + nullable `tenant_id` + NULLS-NOT-DISTINCT identity;
ONE additive migration (`20260830122408` `resolved_at`, applied to the TEST
db — the USER migrates dev). New `Monitoring.SystemNotifications` facade
(`upsert/5` → `:created|:updated|:unchanged|:acknowledged|:error`,
`resolve/1`, `fetch/1`, `fetch_active/1`, `topic/0`) is THE producer API — it
owns upsert-dedup, the acknowledged-`StaleRecord` rescue (returns
`:acknowledged`, never error-logs — the bug `CertificateExpiryChecker` still
has), and broadcast-only-on-visible-change (`{severity, title, message}`;
metadata moves every tick). ⚠️ **Recovery KEEPS the row** (operator request):
`resolve/1` stamps `resolved_at` via the `:resolve` action instead of
destroying, so the admin tab shows it as "Recovered" history while the banner
filters it out. That makes REVIVAL mandatory — a raise against a resolved row
routes to the `:revive` action (clears resolved_at + acknowledged + ack
metadata) because the upsert deliberately leaves acknowledgement alone and a
resolved+acknowledged row would be refused SILENTLY. Producers must ask
`fetch_active/1`, never `fetch/1`. Retention: `DataCleanupWorker`'s
once-per-run installation pass sweeps recovered/acknowledged rows >30d (the
per-tenant sweep cannot see `tenant_id: nil`); a live unacknowledged row is
never swept. New topic
`"notifications:installation"` / `{:notifications_updated, :installation}`.
Producers: `SocketMonitor`'s sustained CRITICAL raises
`system:ports_not_draining` and clears on normal — TRANSITIONS ONLY (healthy
ticks make zero DB calls; one boot-reconcile clear retires a row left by a
previous run), gated by `:socket_monitor_notifications` (false in
`config/test.exs` — the monitor ticks all suite long and would write outside
the sandbox). `HealthController`'s checks MOVED VERBATIM to
`Monitoring.HealthCheck.check/1` (statuses stay STRINGS "UP"/"DEGRADED"/
"DOWN"; deps are an ordered `[{key, dep}]` so the key never reaches the JSON —
`health_controller_test.exs` is the behavior pin and passes unweakened);
new `Workers.HealthCheckWorker` (`*/5`, :maintenance, `unique: [period: 240,
states: :incomplete]`) raises `system:health:<dep>` — DOWN immediately at
`:error`, DEGRADED at `:warning` only after 2 consecutive ticks (streak in
per-node `:persistent_term`, reset-on-restart by design; multi-instance
caveat documented). Surfacing: `LiveUserAuth` loads + subscribes installation
rows ONLY for `is_super_admin`, merges into the existing banner assign; its
ack handler is now UNTENANTED (`Ash.get` as SystemActor — a tenant-scoped get
can never see `tenant_id: nil` rows) and broadcasts on the row's own scope.
⚠️ The admin tab is a LiveComponent and the LiveUserAuth `handle_info` hook
HALTS the message, so the tab refreshes via a `notifications_revision` assign
bumped by that hook and passed down from `AdminLive` — not by subscribing.
**Two real pre-existing bugs fixed en route:** MCP `acknowledge_notification`
passed `acknowledged`/`acknowledged_at`, which the `:acknowledge` action does
not accept → NoSuchInput on EVERY call (the tool had never worked); and its
actor is an API key/tenant, not a user, so `acknowledged_by_id` (argument was
`allow_nil?: false`) pointed the user FK at a tenant id — the argument is now
nullable, meaning "acknowledged by an API client". Operator doc:
`docs/SYSTEM_NOTIFICATIONS.md`. Contracts:
`specs/034-critical-system-event/contracts/` (health one carries an
in-file amendment recording the string-status decision).

**032-staleness-comparability** (Part 1 COMMITTED on branch 032-…: 6c26d75d
status-class/content-type gates + candidate sweeper, 9cc7a81d Oban uniqueness.
Part 2 T001–T019 DONE test-first; T020 quickstart walk OPEN and user-gated) —
staleness relevance & drift. NO migrations: everything rides
`TestUpdateCandidate.diff_summary`, discriminated by `"comparison"` (absent =
adoptable candidate; `status_only`/`body_not_compared` = Part 1;
`body_drift` = Part 2; findings NEVER offer Accept). New pure modules under
`lib/reactive_proxy/testing/`: `EndpointTemplate` (value-shape templates —
digits/UUID/len≥8&>2digits promote, vetoes: first segment, adjacent-var,
api/v\d+/\d+.\d+/ISO-date; `db_prefix/1` = LIKE prefix up to first var),
`BodyPaths` (JSON key-path presence math; ALL drift thresholds are module
attrs here: added ≥3 AND ≥20%, removed all-absent ≥5 samples, Akita map guard
100/50/9-digit-leading, caps 50 bodies/100 cond-evals), `RequestIdentity`
(relevance gate: ConditionEvaluator conditions → query key+value equality →
body ladder exact/json_equal/structural; missing body ⇒ :unknown_body, NEVER
adoptable; lazy body loaders own their errors — evaluate never rescues).
`SimilarityMatcher.analyze/2` now returns `drift_pool` (template-only
siblings + gate failures w/ reasons) and per-match `explanation`
(diff_summary["match"]); wildcard/regex url-condition mocks get pool coverage
via ConditionEvaluator (was ZERO); `matches_pattern?/2` escape-order fixed +
public. Checker: one pending `body_drift` finding per test
(create/refresh like the status finding), volatile-skip (live-vs-live churn:
all-volatile diffs not created, partial ⇒ `volatile_paths` in summary),
`ResponseDiffer.response_body/1|request_body/1` public accessors (nil on read
failure). Sweeper retires drift findings whose every reported path is covered
(`IgnoreRuleMatcher.body_path_ignored?/2`). ⚠️ Gotchas: enrich diff_summary
BEFORE `identical_diff_exists?` (dedup compares stored-enriched vs fresh);
tenant-scan `get_tests_to_check` select MUST include :conditions +
:environment_id + request_* body fields (gate needs them; single-test path
Ash.gets full rows); two live samples disagreeing on a value = volatile ⇒ the
old "two different bodies ⇒ two candidates" behavior is GONE by design
(suppression is contract §4.2). `Test.similarity_config`/`url_pattern_config`
still dead — untouched on purpose. Operator doc: `docs/TEST_STALENESS.md`.
Contract: `specs/032-staleness-comparability/contracts/staleness_findings.md`.

**030-relay-channel-auth** (T001–T025 DONE — both repos implemented, tested,
documented; T026–T028 live validation OPEN and user-gated (quickstart walk,
Observatory `-s 1` sweep incl. http2c/http2_http1, six system-test files →
target 281/0). ALL UNCOMMITTED: proxy changes on `main` (user decides the
030 branch), relay changes in ~/projects/go/reactive-proxy-secure-relay) —
channel auth for the companion relay: ALPN `rpsr/1` (server list
`["rpsr/1","http/1.1"]` — additive, no flag day) negotiates a ≤4096-byte
CRLF-text preamble (magic `RPSR/1`; fields `auth: basic <b64>`,
`client-ip`, `client-port`; unknown keys ignored, duplicates refuse) sent
by the relay as the first bytes inside TLS; after the blank-line terminator
the stream is verbatim forever. Operator decisions: Q1 bespoke text (PROXY
v2-in-TLS rejected), Q2 asserted client-ip = ATTRIBUTION ONLY (recording +
auth_info[:ip]; never satisfies :ip auth — observed peer address feeds
limiter/admission/ip-checks in every state), Q3 no-rpsr ⇒ proceed + warn
once, Q4 relay head-injection DELETED same release; §3.5 connection
pooling/warm-spare REJECTED (no idle relay→proxy connections, ever).
**Mechanics:** parser `SecureIngress.Preamble.parse/1` (pure,
`{:ok, fields, rest} | :incomplete | {:error, reason}`) — the OVER-READ is
load-bearing: relay coalesces preamble+first client bytes into ONE write,
`rest` must become the connection's initial data
(`read_first_tls_leg_data/5` `buffered` param), never a fresh recv. Channel
states (D3): cert-matched ⇒ credential is an extra factor (owed under :all
+password, must resolve SAME user, present-but-invalid ALWAYS refuses) ⇒
identity gains `password_satisfied: true` + `preamble_client_ip`; no-cert +
credential ⇒ credential-FIRST eval (D13 — never `authenticate/2`, its
ip-first order would let an ambient allowlist hit override the credential;
new `Authenticator.resolve_credential_identity/1` returns the full tuple,
policy enforced in SecureIngress with observed-IP evidence) ⇒
`%{channel_auth: auth_info, password_satisfied: true}` shape; no-cert
no-credential ⇒ anonymous (asserted ip DROPPED — spoof guard). Enforcement:
`password_satisfied` skips `tls_leg_require_password` (H1),
`do_authorize_connect`'s password branch (CONNECT), and h2c's
`password_owed_by` (Http2Handler `require_password_user_id` never arms);
`channel_auth` shape has its own clauses in dispatch/claim-slot/h2c-identity/
CONNECT-authorize/recording. Refusals: warn (class only, never credential),
`AuthRateLimiter.record_failure(observed)`, close with ZERO bytes.
Recording: authenticated channels born fully attributed (cert+basic / basic),
`alpn_protocol: "rpsr/1"`. **Defect fixes folded in:** D14 h2c trio pinned in
secure_ingress_h2c_test; D15 malformed-head hang —
`peek_request_headers` now returns `{:error, :malformed_head}`; parity means
FORWARDER-lenient: colon-less header lines are DROPPED (like
`H1PoolForwarder.parse_headers/1`), only a version-less request line is
fatal (⚠️ `:erlang.decode_packet` accepts `GET /x\r\n` as HTTP/0.9 and then
awaits headers forever — `peek_malformed_first_line?` catches it). Relay
side: `internal/relay/preamble.go` `BuildPreamble/3` (golden-vector 89
bytes = proxy parser test, THE cross-repo gate), dialer NextProtos
+rpsr/1, `inject*.go` deleted, startup line `channel_credentials=on/off`,
warn-once via `sync.Once`. **Test gotcha:** Authenticator's IP cache is
global ETS; cleaning it from `on_exit` via `invalidate_proxy_user_cache/1`
REINSERTS the entry — on_exit runs LIFO i.e. BEFORE the sandbox owner
stops, so the reload still sees uncommitted rows; delete the ETS key
directly (`scrub_ip_cache_on_exit` in secure_ingress_preamble_test).
Amendment: SIXTH on 029 listener_behavior.md (§2 ALPN, §5 provenance, new
§9→`specs/030-relay-channel-auth/contracts/preamble_protocol.md`). Docs:
SECURE_INGRESS.md channel-auth section; relay README + specs/002-channel-auth
stub. Load test: basic-mode h2c skip REMOVED (h2c carries credentials via
029 §8 HEADERS or the preamble).

**029-secure-forward-proxy** (T001–T031 DONE incl. two user-requested
amendments; T032 live validation OPEN — needs the USER to start the server
with `PRO=True SECURE_INGRESS_CERTFILE/KEYFILE` (quickstart §0), then
`./system_test/run_system_test.sh system_test/secure_forward_proxy_test.exs`
+ manual quickstart walk, outcomes recorded in quickstart.md. ALL UNCOMMITTED
on branch 029-secure-forward-proxy) — TLS + client-cert auth on the shared
proxy port 8888 via first-byte detection; phase 1 of a companion-agent plan.
Operator doc: `docs/SECURE_INGRESS.md`. Progress truth:
`specs/029-secure-forward-proxy/tasks.md`; wire contract
`contracts/listener_behavior.md` (TWO amendments recorded in-file).
**Core:** `Proxy.SecureIngress` (unrecv → :ssl.handshake w/ verify_peer +
accept-all verify_fun + `certificate_authorities: false` — REQUIRED or
clients silently send no cert; cacerts placeholder needed), fingerprint-
pinned identity via `SSL.ProxyClientCertificate` (global uniqueness,
public-cert-only) + `SSL.ProxyClientCertStore` (per-node ETS, caller-process
refresh, boot load; entries pin rule/mock/spy versions so the accept path is
ETS-only). CONNECT on the TLS leg is PASSTHROUGH-only (TLS-in-TLS impossible
in OTP). Recording: `tls_to_proxy` + `client_cert_fingerprint` on
inbound_connections (ALPN via `:ssl.negotiated_protocol`). Plaintext deny
policy = boot-time `SECURE_INGRESS_PLAINTEXT=deny`.
**AMENDMENT 1 (unified auth model):** `ProxyUser.auth_mode` +
`require_credentials_with_cert` REPLACED by `auth_methods` ⊆
{password, ip, client_cert} + `auth_match` (:any=OR / :all=AND); migration
20260814174357 backfills. Store refuses certs of users without :client_cert
(`:method_not_enabled`); IP-cache query excludes users without :ip; basic
verify requires :password (killed the any-password-for-ip-users quirk);
:all's :ip extra enforced at handshake, :password on the head request via
`Authenticator.resolve_password_credentials/1` (authenticate/2 can't see
certs — never use it for the cert-leg extras); methods strings
cert/cert+basic/cert+ip/cert+basic+ip; basic-auth cache = 8-tuple, IP-cache
slot 3 = {methods, match}. UI: method checkboxes + Any/All + NEW edit modal;
enabling :password on a "not_used"-hash user mints a password shown once —
row-fetch selects MUST include :password_hash or minting silently never
fires. **AMENDMENT 2 (generated access certs):** `:generate` action —
RSA-2048 self-signed (issuer irrelevant, fingerprint-pinned), key returned
ONCE via `__metadata__[:private_key_pem]`, never stored/logged; surfaces:
JSON:API `post :generate` with per-route `metadata` (AshJsonApi 1.7.1
renders top-level response `meta`), MCP `generate_proxy_client_cert`, UI
Generate + one-time reveal. Gotchas: X509.Certificate.self_signed/3 subject
must be a pre-built RDNSequence; put argument defaults in the CHANGE
(AshJsonApi marks defaulted allow_nil?-false args required). System test
`system_test/secure_forward_proxy_test.exs` is ADAPTIVE (pre-run TLS probe
excludes :tls or :no_tls tags; §8 covered when the server has no endpoint
cert); §2 basic-auth-in-tunnel lives in integration (source 127.0.0.3 is
IP-authed, ip wins over basic by design). Tests: integration
`test/integration/secure_ingress_*.exs` (run with `--include integration`),
fixtures `mtls_client/1`+`stranger_client/0` in test/support/mtls_fixtures.ex,
harness test/support/secure_ingress_test_helpers.ex. AuthRateLimiter
accumulates 407s across integration files → `clear_all()` in setups.

**028-upstream-mtls-client** (COMPLETE — ALL 31 TASKS DONE incl. live system
test 5/5 (6.2s) and the T030 manual quickstart (2026-08-13, customer tenant —
outcomes + 2 findings recorded in quickstart.md: openssl s_server single-
connection wedge vs H1 pool keep-alive; identity-LESS dials to cert-demanding
TLS1.3 upstreams used to fail SLOW/unclassified — FIXED as a rider: they now
classify fast as `{:client_cert_required, host}`. Mechanism (OTP 29-verified):
the ssl process keeps a fatal alert's REASON and hands it to the next recv even
after send returned bare :closed — so H1Connection's send/recv error paths
harvest it via a 0ms recv (`classify_stream_error/2`), plus a 0ms post-connect
poll on identity-less dials and connect/SETTINGS-phase clauses in H1Connection +
H2Connector; only the unambiguous `certificate_required` alert classifies, bare
:closed stays generic. Tests: "identity-less dial" describe block in
test/integration/upstream_mtls_handshake_test.exs. SECOND rider fix (found via
that live window): ClientIdentityStore had NO boot load — table empty until the
first 30s periodic tick, so for ~30s after every server restart ACTIVE
identities were not presented (observed live 19:47). Fixed with a
`handle_continue(:initial_load)` gated exactly like the timer (skipped when
`refresh_interval_ms: :disabled` — test env has no sandbox owner at app boot);
tests in test/unit/ssl/client_identity_store_boot_test.exs — NOTE that file
allows itself exactly ONE GenServer.stop of the store: repeated bounces trip
the supervisor restart intensity and tear the app down mid-suite).
MERGED to main as bb92f0d3 via PR #85; the 028-upstream-mtls-client branch is
deleted) — Upstream mTLS client
certificates: tenant-uploaded identities (leaf+chain+key PEM, optional key password)
presented to upstreams matching `host_patterns`. Task list + checkboxes:
`specs/028-upstream-mtls-client/tasks.md` (single source of progress truth); design
decisions in research.md there. `mix precommit` green (4322 tests).
**DONE:** `SSL.UpstreamClientCertificate` resource (+6 error modules, migration applied
to TEST DB ONLY — dev DB deliberately not migrated, user does that), `ClientKeyDecryptor`
(traditional+PBES2-PBKDF2 decrypt; scrypt → `unsupported_key_encryption`; wrong-pw =
ASN.1-garbage MatchError, scrypt = KDF-parse MatchError which wins even with wrong pw),
`ClientIdentityStore` (per-node ETS; `refresh_tenant/1` reads DB IN CALLER process —
sandbox-visible, deliberately unlike SiteCache; poisoned entry ⇒ fail-closed; periodic
reload DISABLED in test config), verifier `certs_keys` injection OUTSIDE the
verify_peer-only branch + new `get_ssl_options_with_identity/3` (R12 wart
`fail_if_no_peer_cert` deleted), H1 pool key + H2 holder key now 6-tuples ending in
`client_identity_fp` (H2AcquireCoordinator upgraded 4-tuple → full 6-tuple), 100ms
post-handshake alert drain in H1Connection + H2Connector SETTINGS-phase classification
→ `{:client_cert_rejected, host, fp}` (NON-retryable), dial-vs-key fingerprint
recheck → `{:client_identity_changed, ...}`. Suites green: unit/ssl 85, streaming
532, mtls integration 11 (run integration files with `--include integration`).
**SURFACES (T017–T024, all test-first, green):** five MCP tools
(`list/create/delete/activate/deactivate_upstream_client_cert`) in
`Mcp.CertificateTools` + mcp.ex + the router MCP tool list; tool create errors render
as `<snake_case_code>: <message>` via `describe_error/1` (module-name underscore =
the JSON:API code); reads allow tenant_admin/test_admin/log_viewer, writes
tenant_admin only. JSON:API on the resource (SSL domain was already routed):
index/get/post/patch/delete + `patch :activate|:deactivate, route: "/:id/(de)activate"`.
Expiry checker gained `:upstream_client_cert` type (ACTIVE certs only; links
`?tenants_tab=client_certificates`). LiveView tab
`tenant_show/client_certificates_tab.ex` (LiveComponent, ServerCertificatesTab
pattern, tab id `client_certificates`; key/password inputs uncontrolled
`phx-update="ignore"`, values dropped from phx-change — never re-rendered).
**GOTCHAS DISCOVERED:** (1) create must NOT accept `:tenant_id` (multitenancy fills
it; accepting makes it a REQUIRED JSON:API body attribute → 400s); (2) nested-route
single-record fetches (GET/:id, PATCH, DELETE) need an explicit PUBLIC `tenant_id`
attribute — AshJsonApi builds the path filter over it and `Ash.Filter.parse_input`
rejects private fields (raw CaseClauseError in ash_json_api helpers); ServerCertificate
had the precedent, `UpstreamCaCertificate` still has this latent bug (task chip
spawned); (3) `pkix_test_data` DEFAULT validity is ~7 days — the shared fixture leaf
is already inside the 30-day expiry-warning window, generate explicit validity for
"far from expiry" cases. **T025** `system_test/upstream_mtls_test.exs` RAN LIVE 5/5 (quickstart §§2–6;
uploads via live MCP so proxy-node cache refreshes synchronously; upstream-H2 covered
by integration, client `--http2` stays manual). Two harness gotchas fixed en route:
(4) system-test files MUST end with `%{failures: f} = ExUnit.run(); System.halt(min(f,1))`
— the runner marks a file with no trailing runner as PASSED with 0 tests; (5)
`SystemTestHelper.receive_mint_response` silently dropped `{:error, ref, _}` stream
entries (H2 RST_STREAM answers, e.g. the codec's INTERNAL_ERROR on a bridge dial
failure) and then blocked 180s in recv — fixed to raise; anything through
`make_proxy_request` that gets RST'd now errors promptly instead of hanging.
**T027 decision:** exporter covers only tests/rules/settings (NO SSL resources) →
no code; exclusion documented in docs/UPSTREAM_MTLS.md (T026, done).
**RIDER (not a 028 task): H2 ALPN negative cache** — `Streaming.H2AlpnCache`
(public ETS `:h2_alpn_negative_cache`, TTL `:h2_alpn_no_h2_ttl_ms` default 60s,
supervised before H2HolderRegistry). `H2ConnectionHolder.acquire/5` consults it
after the registry miss (live holder always wins) and returns
`{:error, {:alpn_no_h2_cached, reason}}`; marks on ALPN-shaped connect errors
(`H2AlpnCache.no_h2_reason?/1`). Fixes the one-wasted-TLS-handshake-per-request
(+ info-log spam) to H1-only upstreams over inbound H2; codec treats the cached
shape as bridge-eligible and logs it at debug. Tests:
`test/integration/h2_alpn_negative_cache_test.exs` (handshake-count assertions
must poll — server-side events land async under load).
Test fixtures: `test/support/mtls_fixtures.ex`
(pkix_test_data MUST use RSA — EC defaults can't handshake TLS1.3 on OTP 29; client
:cert comes back bare, intermediates hidden in :cacerts). ⚠️
`.specify/scripts/bash/update-agent-context.sh` EMPTIES CLAUDE.md — never run it;
edit this file by hand.

**027-observatory-compiled-mode** — Observatory in compiled releases + multi-host
targets + DB schedules. Runner bundle: Dockerfile `runner` stage bakes system_test/ +
load_test/ + a MIX_ENV=dev build + Elixir toolchain + pre-warmed Mix.install cache at
`/app/runner` (built AT that path — Mix manifests embed absolute paths; slim image via
`--build-arg OBSERVATORY_RUNNER=0`; smoke: `scripts/verify_observatory_runner.sh`;
manifest = `RUNNER_MANIFEST`, read by `Observatory.runner_manifest/0`). New Ash
resources `Observatory.Target` (Vault-encrypted `encrypted_{system,load}_api_key` via
write-only sensitive args; tenant ids are PLAIN uuids — they may point at a REMOTE
instance's tenants; `is_local` target seeded at boot by `LocalTargetSeeder`, never
overwritten, not deletable) and `Observatory.Schedule` (cron validated AT SAVE with
Crontab; restrict-on-target-delete). `ScheduleWorker` minutely tick (ProbeScheduler
pattern) replaced the `OBSERVATORY_*_CRON` env vars (REMOVED — DB schedules only, see
docs/OBSERVATORY_COMPILED_MODE.md). `TestRun` gained `target_id`/`schedule_id`
(nilify) + `self_update_ran` + `config["target_snapshot"]`. TestWorker builds runner
env from the run's target (`build_runner_env/3`, contract in specs/027-*/contracts/);
health triage distinguishes `:unreachable`/`:auth_failed`/`:not_test_enabled`.
PullWorker skips git/deps/compile/restart when `self_update_capable?/1` is false
(no .git or no mix). `Observatory.protocols/0` is THE load-test protocol list (LiveView
+ MCP + TestWorker all consume it — they had drifted). Gotchas: test env DISABLES boot
seeding (`observatory_seed_local_target: false` — a boot Task commits OUTSIDE the
ExUnit sandbox and pollutes the test DB); `MIX_ENV=test mix run` boots the app and can
still seed; load_test.exs `PROXY_NODE` resolution lives in
`LoadTest.Common.proxy_node/0` (unset + LOAD_TEST_RUN_ID ⇒ RPC skipped; standalone
keeps the historical local default; `PROXY_COOKIE` overrides the cookie).

**026-reverse-proxy-support** — Reverse Proxy (inbound traffic recording). Two shared
vhost-routed listeners (TLS :8443 / plain :8080) under
`ReactiveProxy.ReverseProxy.{Supervisor, Listener, Ingress, SiteCache}`
(`lib/reactive_proxy/reverse_proxy/`), a `:one_for_one` **sibling** of the forward
`Proxy.Supervisor`. TLS uses a paused handshake (`handshake: :hello`) → SNI →
`SiteCache.match/1` → continue with the site's cert (ALPN h2+http/1.1) or
`handshake_cancel` (no cert ever served for unknown SNI). Ingress enforces the wire
contract (`specs/026-reverse-proxy-support/contracts/ingress_behavior.md`): 421 on
SNI/Host mismatch or unknown Host, 405 CONNECT, 502/503; then dispatches into
`Streaming.Forwarder.handle_connection/3` with **`ctx.reverse`**
(`%{site_id, fixed_upstream, host_header_policy, forward_headers, client_ip}` — see
forwarder.ex moduledoc; codecs treat a missing key as forward behavior). **Four gate
layers**, all must hold: installation flag `config :reactive_proxy, :reverse_proxy,
enabled:` (boot-time, `REVERSE_PROXY_*` env) → Licensing `:reverse_proxy` → tenant
`reverse_proxy_enabled` (+ `max_reverse_sites`, default 10) → site `enabled`; layers
2–4 evaluated by the SiteCache loader (per-node ETS `:reverse_proxy_vhosts` /
`:reverse_proxy_cert_paths`, write-hook local refresh + 30s periodic). Recording:
`http_exchanges.direction` (`:forward|:reverse`, partial index) + `reverse_site_id`
(nilify); inbound_connection rows reuse existing fields (`sni_hostname`, ALPN,
local_port); monitor HTTP tab gained a direction filter. Resources:
`Proxy.ReverseSite`/`ReverseSiteHostname` (hostname globally UNIQUE),
`SSL.ServerCertificate` (Vault-encrypted key, 0600 files, never logged; uploaded only —
ACME future). Surfaces: tenant UI tabs (reverse_sites_tab, server_certificates_tab),
JSON:API `/reverse-sites` + `/server-certificates`, MCP `mcp/reverse_proxy_tools.ex` +
`update_tenant_reverse_proxy`. Docs: `docs/REVERSE_PROXY.md`. Tests:
`test/integration/reverse_proxy_*.exs`.

**023-streaming-proxy / 024-streaming-bridging** — Streaming Proxy (unified forwarding
path, supersedes 021/022). The streaming path is now the **default and only configured
forwarding path**: `Streaming.Forwarder.handle_connection/3` dispatches to per-protocol
codecs — `H1PoolForwarder` (HTTP/1.1), `H2HolderCodec` (HTTP/2), `WebSocketRelay` (WS) —
under `lib/reactive_proxy/proxy/streaming/`, with rules/mocks/spies/recording/inspection
ported into each codec. `PathSelector.select_streaming/3` only falls back to legacy for
`:h2c_upgrade_deferred` and `:protocol_mismatch`. Tenant setting `body_inspect_max_bytes`
(operator-tunable inspection-buffer cap, default 1 MiB) + derived `body_inspection_required`
(written by `Settings.TenantFlags.refresh_for_tenant/1`) only gate inspection-buffer
allocation, **not** path selection.

⚠️ **STALE-CONTEXT WARNING (verified 2026-06-27):** `force_parse_reserialize` and
`body_mutation_required` were **REMOVED** in feature 024 (migrations
`20260515182154` + `20260516103340`). There is **no lever that pins a tenant to legacy**;
do not reason about one. Body-mutating rules are now **refused at rule-compile time**
(`RoutingRules.Transformation.refuse_body_mutation/1`, `RulesCompiler.refuse_body_mutating_rules/1`)
— body mutation is a deprecated feature (`docs/BODY_MUTATION_DEPRECATION.md`), not a
legacy-path trigger.

**What "legacy" still means (verified against code, not just specs):** `http_proxy_server.ex`
is two things. (1) **Shared front door (stays):** TCP/TLS acceptor, auth, and — importantly —
the **CONNECT / HTTPS-MITM ingress** (CONNECT parse, cert selection, `perform_ssl_handshake`,
the blind passthrough tunnel). This is a TLS-termination layer, NOT forwarding: after MITM,
the decrypted inner request **dispatches to the streaming codecs** — inner H2 via
`Http2Handler.dispatch_streaming_or_handle` (`:3532`), inner H1 via `maybe_dispatch_streaming_ssl`
→ `Forwarder` (`:3578`). So CONNECT traffic ALREADY rides streaming for forwarding; the spec's
"CONNECT out of scope" meant the MITM ingress wasn't rewritten, not that CONNECT bypasses
streaming. (2) **Removable legacy forwarding:** the parse-and-reserialize path
(`do_handle_regular_http_request` → `make_upstream_request` → inline-H1 `Process.put` state
machine → `StreamingHttpAdapter`) + the legacy `websocket_handler.ex`, reached only via
`:continue` (auth-undetermined; CONNECT inner H1 hits this same edge) and `{:fallback, raw_bytes}`
(auto-mock test-id — a known defect; legacy WS). The **streaming WS path
(`Streaming.WebSocketUpgrade` + `WebSocketRelay`) is Mint-FREE and live** — `Mint.WebSocket`
survives ONLY in the removable legacy `websocket_handler.ex`, so deleting the legacy path drops
the last Mint.WebSocket dep. Mint HTTP-client deletion already done (FR-024). Streaming H2
integrates with `StreamBudget` (RST_STREAM(REFUSED_STREAM) on exhaustion). Deferred to Phase 3.5:
connection-pool integration (1:1 upstream mapping) + outbound-connection recording
(`http_exchanges.outbound_connection_id` nil on streaming path). H1↔H2 *bridging* default-on
flip (T093) gated on a 7-day canary (T092). The internals guide (`docs/internals/`,
streaming-path chapter) is the current description of this path.

### Commands
- `/specify [feature description]`: Create new feature specification
- `/plan [implementation details]`: Generate implementation plan
- `/tasks [context]`: Create task list from plan

## Integration Testing
**IMPORTANT:** Always run live end-to-end verification after making changes and before committing your code. (`scripts/run_integration_tests.exs` no longer exists — the system_test/ suite replaced it.)

To verify against a live proxy:
1. Ensure the proxy server is running on port 8888: `mix phx.server`
2. Run the affected system-test file(s), e.g.: `./system_test/run_system_test.sh system_test/proxy_flow_test.exs` (never a full sweep without asking)

All test requests are recorded in the database and visible in the monitor at http://localhost:4000/monitor

## System & Load Testing
System tests (`system_test/`, end-to-end against a live proxy) and load tests
(`load_test/`) are run via shell scripts, NEVER directly with `elixir`. For the full
runbooks (prerequisites, remote-server env vars, scenarios, reports), use the
`system-load-testing` skill, or run `./system_test/run_system_test.sh --help` and
`./load_test/run_load_test.sh --help`.

Protocol-conformance suites are a THIRD Observatory run type, not system tests:
`./conformance/run_conformance.sh <suite>` or the Observatory Conformance tab;
per-case results + run-to-run diff, never a gate. Ten suites today —
`h2spec-reverse`/`h2spec-forward` (HTTP/2 at both front doors; the forward one is
docker-only and its diff against the reverse baseline IS the HEADERS peek
loop), `autobahn-server`/`autobahn-client` (WebSocket both directions),
`testssl-ingress`/`testssl-reverse` (TLS), `http-garden-reverse`/
`http-garden-forward` (DIFFERENTIAL HTTP/1.1 against haproxy, nginx and pound at
both front doors) and `http11probe-reverse`/`http11probe-forward` (NORMATIVE
HTTP/1.1 — RFC 9110/9112 MUSTs, 213 cases, plus an external comparison grid of
40+ servers). Autobahn, h2spec-forward, both gardens and both probes are
docker-only; the gardens
need a one-time `./conformance/http_garden_prepare.sh` and the probes
`./conformance/http11probe_prepare.sh`; both forward variants need host
prerequisites their preflights name (h2spec-forward shares the probe's
`/etc/hosts` line on port 18081). ⚠️ The garden's forward echo does NOT use
a host port — `Host: a` pins the port to 80, so the echo owns 80 on a
bridge of its own (`conformance-garden-echo-net`, `172.31.244.10`, created
by the runner) and `/etc/hosts` maps `a` there; `@forward_echo_ip` and that
line must agree (F30 — the host's 80 belongs to caddy). A host-network
proxy container COPIES `/etc/hosts` at creation, so recreate it after an
edit, and never "fix" that with `extra_hosts:` — that key switches docker
from copying to generating and silently drops the machine's own hostname.
⚠️ h2spec-forward NARROWS the tenant's
`allowed_outbound_protocols` to `[http1]` for the run and restores it —
without that a forward `http://` dial takes h2c prior knowledge and 502s
against an H1-only origin (finding F14). ⚠️ The probe's origin
(`Conformance.ProbeUpstream`) never answers 4xx/5xx by design — a strict origin
made 11 cases score as OUR pass. See `docs/CONFORMANCE_TESTING.md`.
⚠️ The suites FOUND defects; the fixing arc landed on `main` 2026-08-29 (the
`conformance-fixes` branch is merged and deleted — do not look for it): the register is
`docs/CONFORMANCE_FINDINGS.md` (FIXED F1–F5, F7–F13, F15–F23, F25–F28; OPEN
in the proxy: F6 `Connection` forwarded upstream, F14 h2c prior knowledge on
a cleartext upstream, F24 `Connection: keep-alive` on a closing error
response; OPEN in the HARNESS: F30, the forward garden needing host port 80)
— READ IT before touching H1 request parsing or the H2 codec.
**Every addressable HTTP/1.1 finding is closed at BOTH front doors**, and as
of 2026-08-24 both normative suites are **0 failed**:
`http11probe-reverse` **159/0/54**, `http11probe-forward` **158/0/55**
(N4 CONNECT is the 55th skip — WAIVED via `Conformance.Waivers`, forward-only,
because CONNECT is that port's purpose),
`http-garden-reverse` **51/0/2**, `http-garden-forward` **51/0/2** — the
garden's two are deliberate and, since 2026-08-27, WAIVED at both doors
(N6 trailing-space chunk-size under bar 1 — green there means failing the
normative suite; N1 bare-LF head under bar 2 — a decision whose REVISIT
trigger is a real client that works through nginx and breaks against us).
All four suites therefore read 0 failed; a red in any of them is new. The last two
H1 changes reversed F1's "chunk-ext grammar not parsed in full" decision
(`H1Grammar.chunk_ext?/1`) and closed F25, a malformed trailer section that
was buffered forever instead of refused.
**The H1 request-head grammar lives in three shared modules and BOTH doors
run all of it** — `Streaming.H1Grammar` (token/tchar/OWS/transfer-coding/
version/Host predicates, plus the `chunk_ext?/1` grammar),
`Streaming.Http1Head` (field-line validity + the head-size
limits) and `H1PoolForwarder.parse_request_head/2`, which is the assembly
point both doors funnel through. Add a new rule THERE, not in one door.
Message-BODY framing is the fourth shared module, `Streaming.H1ChunkedDecoder`
— and note it parses **upstream response bodies** too, so a rule added there
applies in both directions (a refusal is 400 request-side, 502 response-side).
`ReverseProxy.Ingress` keeps its own copy of the same checks only because it
refuses before dispatch. The F3 "forward door stays lenient" decision was
narrowed on 2026-08-23 to a principle: **refuse what we cannot faithfully
represent** (a line we drop but forward, a byte we cannot record, a field two
hops read differently); everything else the client sends still goes through
untouched. See F7 for what that keeps and what it gives up.

<!-- phoenix:elixir-start -->
## phoenix:elixir usage
## Elixir guidelines

- Elixir lists **do not support index based access via the access syntax**

  **Never do this (invalid)**:

      i = 0
      mylist = ["blue", "green"]
      mylist[i]

  Instead, **always** use `Enum.at`, pattern matching, or `List` for index based list access, ie:

      i = 0
      mylist = ["blue", "green"]
      Enum.at(mylist, i)

- Elixir variables are immutable, but can be rebound, so for block expressions like `if`, `case`, `cond`, etc
  you *must* bind the result of the expression to a variable if you want to use it and you CANNOT rebind the result inside the expression, ie:

      # INVALID: we are rebinding inside the `if` and the result never gets assigned
      if connected?(socket) do
        socket = assign(socket, :val, val)
      end

      # VALID: we rebind the result of the `if` to a new variable
      socket =
        if connected?(socket) do
          assign(socket, :val, val)
        end

- **Never** nest multiple modules in the same file as it can cause cyclic dependencies and compilation errors
- **Never** use map access syntax (`changeset[:field]`) on structs as they do not implement the Access behaviour by default. For regular structs, you **must** access the fields directly, such as `my_struct.field` or use higher level APIs that are available on the struct if they exist, `Ecto.Changeset.get_field/2` for changesets
- Elixir's standard library has everything necessary for date and time manipulation. Familiarize yourself with the common `Time`, `Date`, `DateTime`, and `Calendar` interfaces by accessing their documentation as necessary. **Never** install additional dependencies unless asked or for date/time parsing (which you can use the `date_time_parser` package)
- Don't use `String.to_atom/1` on user input (memory leak risk)
- Predicate function names should not start with `is_` and should end in a question mark. Names like `is_thing` should be reserved for guards
- Elixir's builtin OTP primitives like `DynamicSupervisor` and `Registry`, require names in the child spec, such as `{DynamicSupervisor, name: MyApp.MyDynamicSup}`, then you can use `DynamicSupervisor.start_child(MyApp.MyDynamicSup, child_spec)`
- Use `Task.async_stream(collection, callback, options)` for concurrent enumeration with back-pressure. The majority of times you will want to pass `timeout: :infinity` as option

## Mix guidelines

- Read the docs and options before using tasks (by using `mix help task_name`)
- To debug test failures, run tests in a specific file with `mix test test/my_test.exs` or run all previously failed tests with `mix test --failed`
- `mix deps.clean --all` is **almost never needed**. **Avoid** using it unless you have good reason

<!-- phoenix:elixir-end -->
<!-- phoenix:phoenix-start -->
## phoenix:phoenix usage
## Phoenix guidelines

- Remember Phoenix router `scope` blocks include an optional alias which is prefixed for all routes within the scope. **Always** be mindful of this when creating routes within a scope to avoid duplicate module prefixes.

- You **never** need to create your own `alias` for route definitions! The `scope` provides the alias, ie:

      scope "/admin", AppWeb.Admin do
        pipe_through :browser

        live "/users", UserLive, :index
      end

  the UserLive route would point to the `AppWeb.Admin.UserLive` module

- `Phoenix.View` no longer is needed or included with Phoenix, don't use it

<!-- phoenix:phoenix-end -->
<!-- phoenix:ecto-start -->
## phoenix:ecto usage
## Ecto Guidelines

- **Always** preload Ecto associations in queries when they'll be accessed in templates, ie a message that needs to reference the `message.user.email`
- Remember `import Ecto.Query` and other supporting modules when you write `seeds.exs`
- `Ecto.Schema` fields always use the `:string` type, even for `:text`, columns, ie: `field :name, :string`
- `Ecto.Changeset.validate_number/2` **DOES NOT SUPPORT the `:allow_nil` option**. By default, Ecto validations only run if a change for the given field exists and the change value is not nil, so such as option is never needed
- You **must** use `Ecto.Changeset.get_field(changeset, :field)` to access changeset fields
- Fields which are set programatically, such as `user_id`, must not be listed in `cast` calls or similar for security purposes. Instead they must be explicitly set when creating the struct

<!-- phoenix:ecto-end -->
<!-- phoenix:html and phoenix:liveview usage rules moved to lib/reactive_proxy_web/CLAUDE.md
     (loads when working under lib/reactive_proxy_web/). Resync them there with:
     mix usage_rules.sync lib/reactive_proxy_web/CLAUDE.md phoenix:html phoenix:liveview -->
<!-- usage-rules-end -->
