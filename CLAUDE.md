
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

### Why This Matters
- Silent failures make debugging nearly impossible
- Production issues require error logs for root cause analysis
- Error logs help identify patterns and recurring issues
- Without logs, we're flying blind when things go wrong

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

* All test scripts should be placed in the `scripts` directory, such as `scripts/test.sh`
* All docs should be placed in the `docs` directory, such as `docs/PERFORMANCE_GUIDLINES.md`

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

### Structure
- **`.specify/`**: Contains templates and scripts for feature development
- **`.claude/commands/`**: Command definitions for Claude Code workflow
- **`specs/`**: Feature specifications, plans, and task lists organized by feature

### Current Feature
Active feature branch and specifications are tracked in `specs/[feature-number]-[feature-name]/`
Use `.specify/scripts/bash/setup-plan.sh --json` to check current feature context.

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
flip (T093) gated on a 7-day canary (T092). See `docs/LEGACY_CODE_REMOVAL_PLAN.md`,
`docs/STREAMING_POOL_INTEGRATION.md`, `docs/CANARY_024_BRIDGING.md`, `docs/024_HANDOFF.md`.

**021-implement-a-byte** *(superseded by 023)* — Byte-Faithful HTTP/1.1 Forwarding
(mitmproxy-style architecture). A new HTTP/1.1 forwarding path that copies client
request bytes to the upstream verbatim, parsing only for routing/recording. Modules
re-anchored under `lib/reactive_proxy/proxy/streaming/` by feature 023. The original
`PathSelector` was deleted in T060 (partial); `ByteFaithfulForward` remains as the
H1 streaming workhorse pending fold-in to `Streaming.H1Codec`. See
`specs/021-implement-a-byte/`.

**022-byte-faithful-http** *(superseded by 023)* — Byte-Faithful HTTP/2 Forwarding.
Parsed-but-faithful: decodes H2 frames at each hop, preserves header order and values
byte-identically, DATA bytes verbatim, trailers verbatim. The `ByteFaithfulH2Forward`
module was renamed to `Streaming.H2Codec` and the 5 sub-modules
(`H2FrameRouter`, `H2HpackCodecPair`, `H2StreamMap`, `H2FlowControl`,
`H2PrefaceDetector`) moved under `lib/reactive_proxy/proxy/streaming/` by T032-T036.
PUSH_PROMISE still refused. See `specs/022-byte-faithful-http/`.

### Commands
- `/specify [feature description]`: Create new feature specification
- `/plan [implementation details]`: Generate implementation plan
- `/tasks [context]`: Create task list from plan

## Integration Testing
**IMPORTANT:** Always run integration tests after making changes and before committing your code.

To run integration tests for the proxy:
1. Ensure the proxy server is running on port 8888: `mix phx.server`
2. Run the integration test suite: `elixir scripts/run_integration_tests.exs`

The integration tests verify:
- Basic HTTP methods (GET, POST, PUT, PATCH, DELETE)
- Error handling (404s, non-existent domains, connection refused)
- Query parameters and custom headers
- Invalid URIs and edge cases

All test requests are recorded in the database and visible in the monitor at http://localhost:4000/monitor

## System Testing
System tests are **different from integration tests**. They are end-to-end tests that run against a **live, externally running proxy server** (started separately). They are located in the `system_test/` directory.

**Key differences from integration tests:**
- **Integration tests** (`test/integration/`): Run with `mix test`, use in-process test setup, faster
- **System tests** (`system_test/`): Run via shell script against a live server, test real-world scenarios

### Running System Tests
**IMPORTANT:** System tests are run via the shell script, NOT directly with `elixir`.

```bash
# Run all system tests
./system_test/run_system_test.sh

# Run a specific test file
./system_test/run_system_test.sh system_test/body_storage_threshold_test.exs

# Run with network setup (for tests requiring loopback aliases)
./system_test/run_system_test.sh --setup-network

# See all options
./system_test/run_system_test.sh --help
```

### Prerequisites

**Local Testing:**
1. Proxy server must be running on port 8888: `iex -S mix phx.server`
2. Phoenix server should be running on port 4000 (for API-based tenant updates)
3. System test tenants must be set up: `mix run system_test/setup_tenants.exs`
4. API key must be configured in `.system_test_api_key` file

**Remote Testing:**
1. Remote proxy server running and accessible
2. Remote Phoenix server running and accessible
3. API key created in Phoenix UI
4. Environment variables configured (see `env.test.example`)

### Remote Server Testing

System tests can run against remote servers using environment variables:

```bash
# Remote server example
export PROXY_HOST=staging.example.com
export PROXY_PORT=8888
export PHOENIX_HOST=staging.example.com
export PHOENIX_PORT=4000
export TEST_TENANT_ID=your-test-tenant-id
export TEST_API_KEY=your-api-key-here

./system_test/run_system_test.sh
```

See `env.test.example` for all available configuration options.

### Test Reports
Test reports are saved to `system_test/reports/` with timestamps.

## Load Testing
Load tests measure proxy performance under various traffic conditions. They are located in the `load_test/` directory.

### Running Load Tests
**IMPORTANT:** Load tests are run via the shell script, NOT directly with `elixir`.

```bash
# Start the Phoenix server with high file descriptor limits first
./scripts/start_server.sh

# Set up environment variables for remote testing (if needed)
export TEST_API_KEY=your-api-key-here
export LOAD_TEST_TENANT_ID=your-load-test-tenant-id

# Then in a separate terminal, run load tests:
./load_test/run_load_test.sh http       # HTTP/1.1 tests
./load_test/run_load_test.sh https      # HTTPS tests
./load_test/run_load_test.sh http2      # HTTP/2 tests
./load_test/run_load_test.sh websocket  # WebSocket tests

# Run specific scenario
./load_test/run_load_test.sh http -s 3  # Heavy load only

# Run with multiplier
./load_test/run_load_test.sh http -m 2.0  # Double requests

# See all options
./load_test/run_load_test.sh --help
```

### Remote Server Testing
Load tests can run against remote servers using environment variables:

```bash
# Remote server example
export PROXY_HOST=staging.example.com
export PROXY_PORT=8888
export PHOENIX_HOST=staging.example.com
export PHOENIX_PORT=4000
export TEST_API_KEY=your-api-key-here
export LOAD_TEST_TENANT_ID=your-load-test-tenant-id

./load_test/run_load_test.sh http
```

See `env.test.example` for all available configuration options.

### Load Test Scenarios
| # | Scenario | Purpose |
|---|----------|---------|
| 1 | Light load | Baseline performance |
| 2 | Medium load | Normal traffic |
| 3 | Heavy load | High traffic |
| 4 | Peak load | At capacity |
| 5 | Overload | Beyond normal capacity |

### Prerequisites

**Local Testing:**
1. Start server with high file descriptor limits: `./scripts/start_server.sh`
2. Set environment variables: `TEST_API_KEY`, `LOAD_TEST_TENANT_ID`
3. Load Test tenant must exist (created by seeds)

**Remote Testing:**
1. Remote proxy server running and accessible
2. Remote Phoenix server running and accessible
3. API key created in Phoenix UI
4. Environment variables configured (see `env.test.example`)

### Test Reports
Test reports are saved to `load_test/reports/` with timestamps.

For detailed documentation, see:
- `load_test/LOAD_TEST.md` - Load testing guide
- `load_test/TUNING.md` - Performance tuning
- `docs/REMOTE_TESTING_SUPPORT.md` - Remote testing implementation
- `docs/REMOTE_TESTING_SECURITY.md` - Security considerations for test APIs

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
<!-- phoenix:html-start -->
## phoenix:html usage
## Phoenix HTML guidelines

- Phoenix templates **always** use `~H` or .html.heex files (known as HEEx), **never** use `~E`
- **Always** use the imported `Phoenix.Component.form/1` and `Phoenix.Component.inputs_for/1` function to build forms. **Never** use `Phoenix.HTML.form_for` or `Phoenix.HTML.inputs_for` as they are outdated
- When building forms **always** use the already imported `Phoenix.Component.to_form/2` (`assign(socket, form: to_form(...))` and `<.form for={@form} id="msg-form">`), then access those forms in the template via `@form[:field]`
- **Always** add unique DOM IDs to key elements (like forms, buttons, etc) when writing templates, these IDs can later be used in tests (`<.form for={@form} id="product-form">`)
- **CRITICAL: Dynamic IDs in HEEx** — When building dynamic `id` attributes or CSS selectors in HEEx, **never** use `\#{...}` (escaped interpolation). It renders as the literal string `#{...}` in the HTML, breaking JS selectors and crashing LiveView's client-side event processing.

  **Never do this (broken)**:

      id="my-element-\#{@item.id}"
      phx-click={JS.toggle(to: "#menu-\#{@item.id}")}

  **Always do this (correct)**:

      id={"my-element-#{@item.id}"}
      phx-click={JS.toggle(to: "#menu-#{@item.id}")}

  Inside `{...}` attribute expressions, normal Elixir `#{}` interpolation works. For plain string attributes that need dynamic values, wrap the whole value in `{...}`.

- For "app wide" template imports, you can import/alias into the `my_app_web.ex`'s `html_helpers` block, so they will be available to all LiveViews, LiveComponent's, and all modules that do `use MyAppWeb, :html` (replace "my_app" by the actual app name)

- Elixir supports `if/else` but **does NOT support `if/else if` or `if/elsif`. **Never use `else if` or `elseif` in Elixir**, **always** use `cond` or `case` for multiple conditionals.

  **Never do this (invalid)**:

      <%= if condition do %>
        ...
      <% else if other_condition %>
        ...
      <% end %>

  Instead **always** do this:

      <%= cond do %>
        <% condition -> %>
          ...
        <% condition2 -> %>
          ...
        <% true -> %>
          ...
      <% end %>

- HEEx require special tag annotation if you want to insert literal curly's like `{` or `}`. If you want to show a textual code snippet on the page in a `<pre>` or `<code>` block you *must* annotate the parent tag with `phx-no-curly-interpolation`:

      <code phx-no-curly-interpolation>
        let obj = {key: "val"}
      </code>

  Within `phx-no-curly-interpolation` annotated tags, you can use `{` and `}` without escaping them, and dynamic Elixir expressions can still be used with `<%= ... %>` syntax

- HEEx class attrs support lists, but you must **always** use list `[...]` syntax. You can use the class list syntax to conditionally add classes, **always do this for multiple class values**:

      <a class={[
        "px-2 text-white",
        @some_flag && "py-5",
        if(@other_condition, do: "border-red-500", else: "border-blue-100"),
        ...
      ]}>Text</a>

  and **always** wrap `if`'s inside `{...}` expressions with parens, like done above (`if(@other_condition, do: "...", else: "...")`)

  and **never** do this, since it's invalid (note the missing `[` and `]`):

      <a class={
        "px-2 text-white",
        @some_flag && "py-5"
      }> ...
      => Raises compile syntax error on invalid HEEx attr syntax

- **Never** use `<% Enum.each %>` or non-for comprehensions for generating template content, instead **always** use `<%= for item <- @collection do %>`
- HEEx HTML comments use `<%!-- comment --%>`. **Always** use the HEEx HTML comment syntax for template comments (`<%!-- comment --%>`)
- HEEx allows interpolation via `{...}` and `<%= ... %>`, but the `<%= %>` **only** works within tag bodies. **Always** use the `{...}` syntax for interpolation within tag attributes, and for interpolation of values within tag bodies. **Always** interpolate block constructs (if, cond, case, for) within tag bodies using `<%= ... %>`.

  **Always** do this:

      <div id={@id}>
        {@my_assign}
        <%= if @some_block_condition do %>
          {@another_assign}
        <% end %>
      </div>

  and **Never** do this – the program will terminate with a syntax error:

      <%!-- THIS IS INVALID NEVER EVER DO THIS --%>
      <div id="<%= @invalid_interpolation %>">
        {if @invalid_block_construct do}
        {end}
      </div>

<!-- phoenix:html-end -->
<!-- phoenix:liveview-start -->
## phoenix:liveview usage
## Phoenix LiveView guidelines

- **Never** use the deprecated `live_redirect` and `live_patch` functions, instead **always** use the `<.link navigate={href}>` and  `<.link patch={href}>` in templates, and `push_navigate` and `push_patch` functions LiveViews
- **Avoid LiveComponent's** unless you have a strong, specific need for them
- LiveViews should be named like `AppWeb.WeatherLive`, with a `Live` suffix. When you go to add LiveView routes to the router, the default `:browser` scope is **already aliased** with the `AppWeb` module, so you can just do `live "/weather", WeatherLive`
- Remember anytime you use `phx-hook="MyHook"` and that js hook manages its own DOM, you **must** also set the `phx-update="ignore"` attribute
- **Never** write embedded `<script>` tags in HEEx. Instead always write your scripts and hooks in the `assets/js` directory and integrate them with the `assets/js/app.js` file

### LiveView streams

- **Always** use LiveView streams for collections for assigning regular lists to avoid memory ballooning and runtime termination with the following operations:
  - basic append of N items - `stream(socket, :messages, [new_msg])`
  - resetting stream with new items - `stream(socket, :messages, [new_msg], reset: true)` (e.g. for filtering items)
  - prepend to stream - `stream(socket, :messages, [new_msg], at: -1)`
  - deleting items - `stream_delete(socket, :messages, msg)`

- When using the `stream/3` interfaces in the LiveView, the LiveView template must 1) always set `phx-update="stream"` on the parent element, with a DOM id on the parent element like `id="messages"` and 2) consume the `@streams.stream_name` collection and use the id as the DOM id for each child. For a call like `stream(socket, :messages, [new_msg])` in the LiveView, the template would be:

      <div id="messages" phx-update="stream">
        <div :for={{id, msg} <- @streams.messages} id={id}>
          {msg.text}
        </div>
      </div>

- LiveView streams are *not* enumerable, so you cannot use `Enum.filter/2` or `Enum.reject/2` on them. Instead, if you want to filter, prune, or refresh a list of items on the UI, you **must refetch the data and re-stream the entire stream collection, passing reset: true**:

      def handle_event("filter", %{"filter" => filter}, socket) do
        # re-fetch the messages based on the filter
        messages = list_messages(filter)

        {:noreply,
        socket
        |> assign(:messages_empty?, messages == [])
        # reset the stream with the new messages
        |> stream(:messages, messages, reset: true)}
      end

- LiveView streams *do not support counting or empty states*. If you need to display a count, you must track it using a separate assign. For empty states, you can use Tailwind classes:

      <div id="tasks" phx-update="stream">
        <div class="hidden only:block">No tasks yet</div>
        <div :for={{id, task} <- @stream.tasks} id={id}>
          {task.name}
        </div>
      </div>

  The above only works if the empty state is the only HTML block alongside the stream for-comprehension.

- **Never** use the deprecated `phx-update="append"` or `phx-update="prepend"` for collections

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
- See `docs/GENERIC_STREAM_BUFFER_DESIGN.md` for complete architecture

### LiveView tests

- `Phoenix.LiveViewTest` module and `LazyHTML` (included) for making your assertions
- Form tests are driven by `Phoenix.LiveViewTest`'s `render_submit/2` and `render_change/2` functions
- Come up with a step-by-step test plan that splits major test cases into small, isolated files. You may start with simpler tests that verify content exists, gradually add interaction tests
- **Always reference the key element IDs you added in the LiveView templates in your tests** for `Phoenix.LiveViewTest` functions like `element/2`, `has_element/2`, selectors, etc
- **Never** tests again raw HTML, **always** use `element/2`, `has_element/2`, and similar: `assert has_element?(view, "#my-form")`
- Instead of relying on testing text content, which can change, favor testing for the presence of key elements
- Focus on testing outcomes rather than implementation details
- Be aware that `Phoenix.Component` functions like `<.form>` might produce different HTML than expected. Test against the output HTML structure, not your mental model of what you expect it to be
- When facing test failures with element selectors, add debug statements to print the actual HTML, but use `LazyHTML` selectors to limit the output, ie:

      html = render(view)
      document = LazyHTML.from_fragment(html)
      matches = LazyHTML.filter(document, "your-complex-selector")
      IO.inspect(matches, label: "Matches")

### Form handling

#### Creating a form from params

If you want to create a form based on `handle_event` params:

    def handle_event("submitted", params, socket) do
      {:noreply, assign(socket, form: to_form(params))}
    end

When you pass a map to `to_form/1`, it assumes said map contains the form params, which are expected to have string keys.

You can also specify a name to nest the params:

    def handle_event("submitted", %{"user" => user_params}, socket) do
      {:noreply, assign(socket, form: to_form(user_params, as: :user))}
    end

#### Creating a form from changesets

When using changesets, the underlying data, form params, and errors are retrieved from it. The `:as` option is automatically computed too. E.g. if you have a user schema:

    defmodule MyApp.Users.User do
      use Ecto.Schema
      ...
    end

And then you create a changeset that you pass to `to_form`:

    %MyApp.Users.User{}
    |> Ecto.Changeset.change()
    |> to_form()

Once the form is submitted, the params will be available under `%{"user" => user_params}`.

In the template, the form form assign can be passed to the `<.form>` function component:

    <.form for={@form} id="todo-form" phx-change="validate" phx-submit="save">
      <.input field={@form[:field]} type="text" />
    </.form>

Always give the form an explicit, unique DOM ID, like `id="todo-form"`.

#### Avoiding form errors

**Always** use a form assigned via `to_form/2` in the LiveView, and the `<.input>` component in the template. In the template **always access forms this**:

    <%!-- ALWAYS do this (valid) --%>
    <.form for={@form} id="my-form">
      <.input field={@form[:field]} type="text" />
    </.form>

And **never** do this:

    <%!-- NEVER do this (invalid) --%>
    <.form for={@changeset} id="my-form">
      <.input field={@changeset[:field]} type="text" />
    </.form>

- You are FORBIDDEN from accessing the changeset in the template as it will cause errors
- **Never** use `<.form let={f} ...>` in the template, instead **always use `<.form for={@form} ...>`**, then drive all form references from the form assign as in `@form[:field]`. The UI should **always** be driven by a `to_form/2` assigned in the LiveView module that is derived from a changeset

<!-- phoenix:liveview-end -->
<!-- usage-rules-end -->
