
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

## 🚫 NEVER MERGE main INTO A BRANCH — REBASE 🚫
**ABSOLUTE RULE: to bring a branch up to date with `main`, REBASE onto it. NEVER merge `main` into the branch.**

This means:
- ✅ `git fetch origin main && git rebase origin/main`
- ❌ DO NOT run `git merge origin/main` on a feature branch
- ❌ DO NOT "merge main in" to resolve a PR's conflicts, or because CI ran against an older base
- ❌ DO NOT leave `Merge remote-tracking branch 'origin/main'` commits in a PR

A rebase puts the branch's own commits on top of `main`, so the PR shows
only its own work and its history reads as one line. Merging `main` in
buries the branch's commits among upstream ones and adds merge commits that
say nothing about the change.

A rebase rewrites the branch's commits, so pushing it afterwards needs
`--force-with-lease` (never a bare `--force`). That is still a push: the
push rule above applies unchanged, and force-pushing a branch someone else
may have checked out needs the user's explicit go. Rebase BEFORE the first
push where you can — there is nothing to force then.

Rebasing a branch onto `main` is not the same thing as squashing or
rewriting commits the user asked to keep; those remain off limits.

**If you merge `main` into a branch, you are violating a critical rule.**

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
- Use `mix test.changed` (`--list` to preview, `--base origin/main` for the whole branch) to run the tests that reference what changed; it takes seconds where the suite takes minutes. `mix precommit` runs it too; CI runs the full suite.
- Test VMs run with `ELIXIR_ERL_OPTIONS="+sbwt none +sbwtdcpu none +sbwtdio none"` (CI job env, `Mix.Tasks.Test.Changed.Partitions` (which `scripts/run_parallel_tests.sh` runs), and the deploy user's `~/.bashrc` on the dev box): BEAM schedulers otherwise busy-wait and a suite pins every core between tests, starving the proxy container on the 4-core dev box. CI runs on hosted runners, sharded (`.github/workflows/elixir.yml`: 8 unit and 2 integration partitions), and keeps the flags only to stay in step. Keep the three places in step.
- **Never** abbreviate Alternera to `ap` in a name: spell it out as `alternera_` or `alternera-` (`AP_` likewise becomes `ALTERNERA_`, and a new HTTP header is `Alternera-…`, with no `X-` prefix: RFC 6648 deprecates it) in functions, components, CSS classes and custom properties, storage keys, headers, env vars, and database, container and temp-file names. `ap` appears only in the record of the rename (`docs/RENAME_TO_ALTERNERA.md`, `scripts/rename_to_alternera.sh` and its test); a local variable that merely happens to be called `ap`, like `argparse` in `conformance/http_garden/driver.py`, is not the abbreviation.
- The product is **Alternera** (`Alternera.*`, `:alternera`, `ALTERNERA_*`); "proxy" names only the component (the forward and reverse proxy, `Alternera.Proxy.*`, `ALTERNERA_PROXY_PORT`). A new `Alternera-…` header the proxy or a plugin sends goes into `@own` in `Alternera.Proxy.ControlHeaders`: every other `alternera-*` header is a client's control header, which becomes an automatic label and a test condition and is left out of diffs and similarity matching.
- For a performance problem (a slow proxy, a disappointing load run), start with `docs/PERFORMANCE_TROUBLESHOOTING.md`: first checks and known causes by symptom. Add a cause there once it is measured.

### Recompiling after code changes

**DO NOT use `recompile()` via project_eval** - the timeout doesn't work and it hangs.

Instead, use one of these methods:

1. **For specific module changes** - use `r(ModuleName)` via project_eval (~86ms, fast):
   ```
   mcp__tidewave__project_eval(code: "r(Alternera.Proxy.HttpProxyServer)")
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
  - **One carve-out, inside LiveView streams only.** `<.icon>` builds `class={[@name, @class]}` at runtime, which makes the class a *dynamic*; change tracking is off inside a stream, so that identical string is re-sent for every row of every insert. In a stream row, and only there, write the span out as a literal — `<span class="hero-chevron-right w-3.5 h-3.5 …" />` — so it is a template static shared across the whole diff. Every such site carries a comment saying so (`grep -rnE "(rather than|not) <\.icon>" lib`); if `<.icon>` ever grows markup of its own (an `aria-hidden`, a variant prefix), update those sites with it. Outside streams, always use `<.icon>`.
- **Always** give a page's name, tabs and buttons to the frame: `<Layouts.app page={:list | :record | :settings | :workspace | :guide}>` with `<:heading><.page_heading title=…>` (its `<.help_link>` inside; a page under a list gives its crumbs to the slot, `<:heading :let={crumbs} crumbs={[{"Systems", path}]}><.page_heading crumbs={crumbs} …>`, which also draws the sidebar's "Back to" row), `<:lede>` for the opening sentence, `<:actions>` for its buttons (`alternera-btn-sm`, at most one filled and it is last, "New …" among them; a secondary one's word in `alternera-bar-label`) and `<:sections>` with a `<.side_nav>` for a record's sections or a section's lists (`numbered`, for G 1–9), which the sidebar shows in place of the main menu. **Never** write an `<h1>`, a breadcrumb, a "Back to …" link or a `max-w-7xl` in a page: `Alternera.Credo.Check.PageShell` refuses them, and a new route needs its type in `test/alternera_web/page_types_test.exs`
- **Always** use `<.callout kind={:warning | :error | :info | :success}>` (`AlterneraWeb.Components.Callout`) for a status box: a warning, error, notice or success message shown as a block. **Never** tint a block's background in a status colour (`bg-amber-50 dark:bg-amber-900/30` and its yellow, orange, red, blue, green siblings): on the dark theme it renders as a muddy brown or olive wash. The callout keeps the card neutral and puts the colour in a left stripe, the icon and the title. Badges and pills are not blocks and keep their tints. Where a callout cannot fit (a stream row, a table header), write the same look by hand: `bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-amber-500`.
- **Always** draw a card (the white, dark gray-800 box with a border, shadow and rounded corners that holds a section, table or panel) with `alternera-card` from `assets/css/app.css`, or `<.alternera_section>` when it has a titled header, adding only padding, margin and layout utilities beside it (`class="alternera-card p-6 mb-6"`). **Never** write out `bg-white dark:bg-gray-800 border … shadow rounded-lg` again. The page tab-bar wrappers around `<.alternera_tabs>` are not cards (no border) and keep their own classes
- **Always** style a plain HTML `<table>` with `alternera-table` (plus `alternera-table-compact` for the denser px-3 rows, or `alternera-table-plain` for a borderless stats table inside a card): it styles its own `thead`, `th`, `tbody` and `td`, so a cell carries only what differs (`text-right`, `font-mono`, a width) and the text size sits on the table. **Never** write out `px-4 py-2 text-left text-xs font-medium text-gray-500 … uppercase` on header cells again. A resizable, sortable list is `<.alternera_simple_table>` instead
- **Always** render a key/value list with `<.alternera_detail_list layout="grid" | "rows" | "inline">` (`size="xs"`, `cols`, `label_width`; items as `<:item label=… class=…>`, `:if`/`:for` on items), and a row a helper builds with `<.detail_row>` inside a rows list. **Never** hand-write `<dt class="text-gray-500 dark:text-gray-300">` rows again; a glossary of prose terms is not a key/value list and keeps its own markup
- **Always** use the imported `<.input>` component for form inputs from `core_components.ex` when available. `<.input>` is imported and using it will will save steps and prevent errors
- A `class` passed to `<.input>` is the control's layout (width, margins) and replaces only the default `mt-2 block w-full` (plus `sm:text-sm sm:leading-6` at the default size); the look and the error border stay (a checkbox is the exception: its `class` is its whole style). Pick a compact size with `control_size="sm"` or `control_size="xs"`
- **Always** style a hand-written text input, select or textarea with the `alternera-input` classes in `assets/css/app.css` (`alternera-input`, `alternera-input-sm`, `alternera-input-xs`, plus `alternera-input-error` for the error state), adding only layout utilities beside them (`class="alternera-input-sm w-48 font-mono"`). **Never** write out the border, background, padding and focus utilities again: they are in Tailwind's components layer, so any utility on the element wins over them
- **Always** style a hand-written checkbox with `alternera-check` and a radio with `alternera-radio`, adding only layout utilities beside them. The forms plugin is not loaded, so `rounded`, `border-*`, `text-blue-600` and `focus:ring-*` do nothing on a native control: colour is `accent-*`, set in those classes. A switch that hides its checkbox (`sr-only`) is the exception
- **Always** style a button, or a link styled as one, with `<.alternera_button>` or the `alternera-btn` classes: `alternera-btn` plus one of `alternera-btn-primary`, `alternera-btn-secondary`, `alternera-btn-danger`, `alternera-btn-success`, `alternera-btn-warning`, `alternera-btn-outline`, `alternera-btn-danger-outline` (a destructive action that is not the row's main one: Discard, Clear, a trash icon), optionally `alternera-btn-sm` or `alternera-btn-xs`; a button holding only an icon is `alternera-icon-btn`. Add only layout utilities beside them. Text links, menu rows (`alternera-menu-item`) and one-off buttons whose look follows their state keep their own classes
- **Always** build a framed row of options with one selected (Any host / Specific hosts, Tree / Table, a mode picker) as a segmented control: `alternera-segmented` on the group (with `role="radiogroup"` or `role="group"` and an `aria-label`) and `alternera-segment` on each button, the selected one marked by `aria-checked="true"` (`role="radio"`) or `aria-pressed="true"`. The look follows that attribute, so the class list stays static and a `JS.set_attribute` can flip it; add only padding beside them (`alternera-segment px-3`). **Never** pick the option colours with an `if(selected, do: "bg-blue-600 text-white", …)` again
- **Always** draw a filter panel's Pause/Resume, Refresh and Clear buttons with `<.pause_button paused={…}>`, `<.refresh_button disabled={…} loading={…}>` and `<.clear_filters_button disabled={…}>` (`AlterneraWeb.Components.FilterActions`; `compact` for the icon-only ones in a collapsed panel header), putting `id`, `phx-click`, `phx-target` and `:if` on them as on a button. Another button in the same action row (Search, Cancel) takes their box by hand: `alternera-btn alternera-filter-btn` plus `alternera-btn-primary` or `alternera-btn-neutral`, or `alternera-icon-btn alternera-filter-icon-btn alternera-icon-btn-primary` when compact. Being paused keeps its icon and its word, never the amber alone. **Never** write out the `min-w-[90px] px-3 py-2 … bg-amber-700` / `p-1.5 rounded transition-colors` buttons or their spinner `<svg>` again
- **Prefer the `<.alternera_*>` component to hand-written `alternera-*` classes** wherever one exists: a new badge is `<.alternera_badge color=…>`, a new button `<.alternera_button>`, a new card with a titled header `<.alternera_section>`. Write the `alternera-*` classes out by hand only where the component cannot go (a LiveView stream row, a helper that returns a class, a CSS rule)
- **Always** style a badge or pill with `<.alternera_badge>` (new code: see the rule above), or else the `alternera-pill` classes: `alternera-pill` (plus `alternera-pill-round` for a fully round one) and one `alternera-pill-<colour>`; a helper that picks a colour returns just `alternera-pill-<colour>`. **Never** write out a `bg-*-100 text-*-800 dark:…` recipe again. The monitor table's filled `.alternera-tbadge` is its own look. Pass/fail outcomes must stay readable with red-green colour blindness: the Observatory's come from `ObservatoryLive.StatusColours` (sky for a pass, orange for a failure), and every pill says its outcome in words
- **Always** copy to the clipboard with `<.copy_button id=… text=… | selector=… | container_id=…>` (`AlterneraWeb.Components.CopyButton`, an `alternera-icon-btn` on the `CopyContent` hook; `size={:sm}` in dense rows), and show a command or snippet the user copies with `<.code_block id=… phx-no-format>…</.code_block>`, which copies its own text as shown. **Never** hand-write a `phx-hook="CopyContent"` button or keep a second copy of a block's text in a `data-copy-text`
- **Always** build a dropdown of actions with `<.actions_menu id=… palette_scope=…>` (`AlterneraWeb.Components.ActionsMenu`, on the `ActionsDropdown` hook): one `<:group>` per block between dividers, each item an `alternera-menu-item` (`alternera-menu-item alternera-menu-item-danger` for Delete), plain `phx-click` events (the hook closes the menu on a pick), `fixed` inside a clipping ancestor, a `<:trigger>` slot and `trigger_class` for a trigger other than the grey "⋮ Actions" button. A popover the server toggles (an assign flipped by a toggle event) opens a `<.popover_panel :if={…} on_close="close_…">`. **Never** hand-write the `data-actions-menu` wrapper or the `absolute right-0 top-full … shadow-lg` panel again
- **Always** build an underline tab bar with `<.alternera_tabs id=… active=… on_change=…>` (`target={@myself}` in a LiveComponent, `size="sm"` for a compact sub-tab bar inside a panel; the active tab arrives as `phx-value-tab`). Tabs that share a row with other controls style their buttons with `alternera-tab` (plus `alternera-tab-active` on the active one, `alternera-tab-sm` for small text) and add only padding and layout beside them. **Never** write out the `border-b-2 border-blue-500 text-blue-600 …` / `border-transparent text-gray-500 …` pair again
- **Always** draw an on/off switch with `<.enabled_switch>` (a form field: a checkbox posting `"true"`/`"false"`) or `<.switch_button id=… checked=… phx-click=…>` (an immediate action: a `role="switch"` button), both in `AlterneraWeb.Components.EnabledSwitch`; they share the `alternera-switch` / `alternera-switch-knob` look. **Never** hand-write a `h-4 w-7 rounded-full` track and translating knob again
- **Never** close a modal on a click beside it: `<.alternera_modal>`'s backdrop does nothing, and a modal closes only on ×, its Close or Cancel button, and Escape. A stray click must not throw away what a modal holds. Menus and popovers (`<.actions_menu>`, `<.popover_panel>`) are not modals and still close on a click outside
- **Always** draw the rotating chevron of a collapsible header, tree row or section toggle with `<.disclosure_chevron open={…}>` (`AlterneraWeb.Components.Disclosure`; `size={:sm}` for rows, `spin={false}` for a client-side toggle), and a collapsible panel's chevron-and-title button with `<.collapse_toggle collapsed={…} title=… count=… subtitle=…>`. The chevron turns on its `data-open` attribute (`.alternera-chevron[data-open]`), not a `rotate-90` class; a `JS` toggle flips it with `JS.toggle_attribute({"data-open", "true"}, to: …)`. In a stream row write it out as `<span class="hero-chevron-right alternera-chevron …" data-open={…} aria-hidden="true" />` (the icon carve-out above). **Never** hand-write `hero-chevron-right … transition-transform … rotate-90` again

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

## Header names: lower-cased once, spelling kept

* A head's names are lower-cased **once**, where the head is parsed
  (`Proxy.Streaming.Http1Head.parse_header_lines/1`; HTTP/2 names arrive
  lower case). That list (`parsed.headers`, an upstream's response headers)
  **is** the lower-cased form: match its names as they are (`{"host", v}`,
  `name == "content-length"`, `List.keyfind/3`). **Never** lower-case a name
  of it again.
* The spelling is **never changed**: the upstream and the client are sent a
  header as it was received (the raw `headers_block`, the response's
  `response_header_case`) or as a step set it. The lower-cased form is for
  matching, rules and comparison only.
* A name spelled either way (a line of the raw block, a recorded head, a
  step's headers) is compared with `Alternera.HeaderUtils.lower?/2`,
  `lower_in?/2` or `lower_among/2`: they test the size first, then fold
  ASCII case byte by byte, and lower-case nothing. **Never** write
  `String.downcase(name) == "host"` or `String.downcase(name) in names` in a
  loop over a head: that lower-cases every header to find one, and a request
  was lower-cased about 300 times that way.
  `test/alternera/proxy/header_name_case_test.exs` fails on it, and
  Credo (`Alternera.Credo.Check.ProxyLowerCasing`, in `credo/checks/`)
  flags every `String.downcase` and `HeaderUtils.downcase` in the sources
  that handle a head. What has to be lower-cased there says which it is:
  `HeaderUtils.lower_value/1` for a value (a host, a media type,
  `keep-alive`), `HeaderUtils.entering_name/1` for a name where it enters
  in a spelling nobody has settled (a raw head line, a head a step, a mock
  or an answer wrote, an upstream's HTTP/2 head); whether a name is lower
  case is `HeaderUtils.lower_case?/1`. A new `entering_name` is a claim
  that no earlier code lower-cased that name: check it. **Never**
  lower-case a header name of a parsed or decoded list: an
  HTTP/2 list that passed `HeaderTranslator.validate_request/1` is lower
  case already (the door refuses any other), exactly as `parsed.headers`
  is.
* A step's header names are lower-cased **once, when the step is
  prepared**: a header location from `Plugin.Location.parse/1` or
  `Plugin.Location.header/2` carries `:lower`, and the runner keeps an
  index of the names steps spelled, which reaches the doors three ways:
  the request's `pipeline_state.header_names` (the H1 request rebuild),
  the exchange's `request_header_names`/`response_header_names` (the next
  phase, the recorder) and `Runner.Result`'s `header_names` (the response
  transforms); `docs/internals/chapters/streaming-path.adoc` has the
  detail. A plugin that builds header locations itself builds them with
  `Location.header/2` in `init/1`/`load/1` (a constant name: a literal
  `lower:`), **never** per call; compare locations with
  `Location.same?/2`, not `==`.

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

- **IMPORTANT**: For high-frequency LiveView updates (HTTP exchanges, WebSocket messages, SSL errors, rule executions, passthrough stats), use `Alternera.StreamBuffer` instead of direct PubSub subscriptions
- StreamBuffer batches messages every 100-1000ms (configurable per stream) to prevent LiveView process mailbox overflow
- This reduces message processing by 98%+ under high load (1000+ msg/sec)

**Producers** (broadcasters) use StreamBuffer:
```elixir
# OLD (direct PubSub - avoid for high-frequency streams):
Phoenix.PubSub.broadcast(Alternera.PubSub, topic, {:new_request, request})

# NEW (via StreamBuffer):
Alternera.StreamBuffer.add_message(:http_exchanges, {:new_request, request})
```

**Consumers** (LiveViews) subscribe to batched messages:
```elixir
# In mount/3:
Alternera.StreamBuffer.subscribe(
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
    Alternera.StreamBuffer.unsubscribe(self())
  end
  :ok
end
```

**Key Points**:
- Batch format: `{:stream_batch, stream_type, %{messages: [...], count: N, timestamp: ..., dropped: N}}`
- Tab-aware: Use `update_active_streams/2` when switching tabs
- Pause-aware: Use `update_pause_state/3` for pause/resume
- Graceful degradation: Messages dropped when buffer full (better than crash)
- Across nodes: `StreamBuffer.ClusterRelay` forwards a stream to clustered nodes with a watcher, with no change to producers or consumers. A new stream of per-row events goes in its `@relayed_base_streams`; a node's own aggregates stay out, or a view flips between nodes
- See the "Live views and the stream buffer" section of
  `docs/internals/chapters/observability.adoc` for the architecture

* All test scripts should be placed in the `scripts` directory, such as `scripts/start_server.sh`
* Documentation we commit goes in the `docs` directory, such as `docs/STORAGE_CONFIGURATION.md`; drafts, research and other working material go in `notes/` (see "Working notes" below)

## Working notes (`notes/`)

`notes/` holds working material that is not part of the product: design
drafts, research, plans, reviews (`notes/reviews/`), mockups
(`notes/mockups/`), benchmarks and spikes. Git ignores the whole directory.
`docs/` holds only documentation we commit, so an untracked file there is a
document someone forgot to commit, or a note in the wrong place.

- **Always** write a note to the **main checkout's** `notes/`, also when
  working in a worktree: a worktree's own `notes/` is lost when the worktree
  is removed. From a worktree the main checkout is
  `$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")`.
- Start a note with its date and its status: draft, decided, built or parked.
- **Never** cite `notes/` from code, a commit message or a committed document:
  nobody else has the file. When something is built, its lasting facts go in
  `docs/internals/`, `docs/user/` or the moduledocs.
- **Never** commit a note unless the user asks. To publish one, move it to
  `docs/` (a design record to `docs/design/`, listed in its `README.md`).
- The directory has no history and no backup: **never** run `git clean` with
  `-x` or `-X` in the main checkout, and ask before deleting a note.

## Plugin SDK (`10e-ab/alternera-sdk`)

`Alternera.Plugin` and the modules under it live in `alternera_plugin_sdk`,
which depends on nothing of the proxy; what it needs comes through
`Plugin.Host`. `alternera_plugin_editor` is the step editor contract,
`Alternera.Plugin.Editor`, apart from the SDK so that the SDK stays free of
LiveView; `alternera_ui_kit`, `alternera_resource_sdk` and
`alternera_resource_ui` complete the five. They live in their own repository,
[10e-ab/alternera-sdk](https://github.com/10e-ab/alternera-sdk) (Apache 2.0),
with their own CI and an example plugin, and the proxy and every package
under `packages/` take them through `sdk/1` in their `mix.exs`: from Hex
(`~> 0.10.8` for `alternera_plugin_sdk`, `~> 0.10.3` for
`alternera_plugin_editor`, `~> 0.10.1` for `alternera_ui_kit`, `~> 0.10.0`
for the two resource packages),
or from a checkout when `ALTERNERA_SDK_PATH` names one (an absolute path;
`sdk/1` refuses a relative one). To change a contract and the proxy
together, check alternera-sdk out, point `ALTERNERA_SDK_PATH` at it, run
this suite against it (the SDK's own CI runs only its packages' tests), and
publish the SDK change to Hex before the proxy's change that bumps the
requirement in every `sdk/1`; `test/alternera/sdk_tag_test.exs` fails when
the copies of `sdk/1` disagree.

The plugin hosts' runtime and the two plugins on it, `alternera_plugin_hosts`,
`alternera_plugin_camel` (with the Java Camel host) and
`alternera_plugin_command`, live in
[10e-ab/alternera-camel](https://github.com/10e-ab/alternera-camel)
(Apache 2.0), listed in `config/plugin_packages.exs` (read by `mix.exs`):
from Hex (`~> 0.9.6`), or from a checkout when `ALTERNERA_CAMEL_PATH` names
one (an absolute path). Their hosts are installation settings: the
`alternera_plugin_camel:` and `alternera_plugin_command:` sections of the
YAML file `ALTERNERA_PLUGINS_CONFIG` names (in dev `config/plugins.yaml`;
`examples/plugin_hosts/plugins.yaml` is the example set). Their tests through real pipelines stay here
(`test/alternera/plugins/camel_*`, `command_*`, `test/alternera/plugin_hosts/`)
and run the Camel host at `HostSpec.default_root()`, the package's
`plugin_host`: they skip unless it is built, which only a checkout does
(`alternera_plugin_camel/build_hosts.sh` there). To change these packages
and the proxy together, point `ALTERNERA_CAMEL_PATH` at the checkout, build
the host, and run those tests.

The Amazon SQS plugin, `alternera_plugin_sqs`, left the same way, for
[10e-ab/alternera-sqs](https://github.com/10e-ab/alternera-sqs) (Apache
2.0, its own CI, its internals chapter with it): the proxy takes it
through `config/plugin_packages.exs`, from Hex or from a checkout named by
`ALTERNERA_SQS_PATH` (absolute). Its proxy-side tests
(`test/alternera/plugins/sqs_run_test.exs`, the SQS trigger tests under
`test/alternera/pipelines/`) stay here. To change it and the proxy
together, point `ALTERNERA_SQS_PATH` at a checkout, run those tests, and
publish the package to Hex before the proxy change that needs the new
version.

The Anypoint MQ plugin, `alternera_plugin_anypoint_mq`, left the same way
for [10e-ab/alternera-anypoint-mq](https://github.com/10e-ab/alternera-anypoint-mq)
(Apache 2.0) with its own tests, user guide page and internals chapter; the
proxy takes it from Hex through `config/plugin_packages.exs`, or from a
checkout when `ALTERNERA_ANYPOINT_MQ_PATH` names one (absolute). Its
behavioural tests with the proxy around stay in `test/` here.

The WebAssembly framework and the plugins on it
(`alternera_plugin_wasm_framework` with its Rust host program
`alternera_wasm_host`, `alternera_plugin_javascript`, `alternera_plugin_lua54`,
`alternera_plugin_wasm_module`) live the same way in
[10e-ab/alternera-wasm](https://github.com/10e-ab/alternera-wasm) (Apache
2.0, with their internals chapters), listed in `config/plugin_packages.exs`:
from Hex (`~> 0.9.10`), or from a checkout when `ALTERNERA_WASM_PATH` names
one. Docker, the dev container and CI take the host program from the
framework's GitHub release with `mix alternera.wasm_host --fetch`, checked
against the checksums the Hex package ships. Their tests that need the
proxy stay here (Lua 5.4 against Script, uploads, export and import, the
load profiles): run them against a change there before it is released.

`packages/alternera_json_schema` is a library, not a plugin: the JSON Schema
check (`Alternera.JsonSchema`) the two Validate packages and the proxy
share. It lives here only and is not on Hex.

`packages/alternera_plugin_map` is built the same way, on the SDK and the
editor alone. The contract's behavioural tests stay in `test/`, and `mix
test.changed` does not map a change there to tests, so run them by hand; a
package also has a `test/` of its own, the contract checked with the SDK's
kit (`Alternera.Plugin.Test`, `Plugin.Test.Contract`) and no proxy around,
run with `cd packages/<name> && mix test` (CI runs it). A package editor's JavaScript is
a colocated hook in its HEEx (`<script :type={Phoenix.LiveView.ColocatedHook}
name=".X">`; the web rule against `<script>` in HEEx is the proxy's, not a
package's), and `mix alternera.plugin_assets` writes the two generated files
that bring every package's hooks and Tailwind classes into the bundle
(`assets/js/plugin_hooks.js`, `assets/css/plugin_sources.css`); `mix
assets.build` and `mix phx.server` run it, and both files are git-ignored
because a build with `config/plugins.exs` (written by `mix alternera.plugin`,
`docs/WRITING_PLUGINS.md`) writes other content. A package that
ships a hook needs `compilers: [:phoenix_live_view] ++ Mix.compilers()` in
its `mix.exs`.

## Finance resource package (`10e-ab/alternera-finance`)

`alternera_resources_finance` (currencies, exchange rates, units of measure,
VAT codes) lives in its own repository,
[10e-ab/alternera-finance](https://github.com/10e-ab/alternera-finance)
(Apache 2.0), with its own CI. The proxy takes it from Hex (listed in
`config/plugin_packages.exs`), or from a checkout when `ALTERNERA_FINANCE_PATH` names one (an
absolute path). It stays opt-in: a build hosts it only when
`resource_domains` in `config/plugins.exs` lists
`Alternera.Resources.Finance`, and `config/test.exs` does, because the
proxy's resource tests use it as their fixture. To change it and the proxy
together, point `ALTERNERA_FINANCE_PATH` at a checkout, run this suite, and
publish the package to Hex before the proxy change that needs the new
version.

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

- A plugin's own mechanism goes in the `docs/internals.adoc` next to its
  code, included by `docs/internals/plugins.adoc`, a second book that an
  extracted plugin's chapter leaves with it. The SDK's chapters, the contract
  included, stayed when the SDK left: `docs/internals/sdk/*.adoc`, first in
  that book, and a change to the contract in alternera-sdk updates them
  here; `docs/internals/` keeps how the proxy registers plugins and how
  the runner calls them. Link between the two books with
  `xref:plugins.adoc#id[text]` and `xref:index.adoc#id[text]`.
- Prose: concrete, present tense, mechanism and reasons; no marketing, no
  status reports. A real code bug goes into a task chip, and the guide
  documents the current behaviour honestly in the meantime.
- Numbers, module names and config keys must match the code literally.
- A wrapped line that starts with a number can become a list item; rewrap.
- Render check before committing a docs change (the `rouge` gem warning is
  pre-existing noise, anything else is yours):
  `ASDF_RUBY_VERSION=3.4.3 asciidoctor -o /dev/null --failure-level=WARN docs/internals/index.adoc docs/internals/plugins.adoc`
- Diagrams: edit the Mermaid block in the chapter, then run
  `scripts/build_internals_docs.sh` (needs `mmdc`) and commit the
  regenerated SVG with the chapter. The script pins Mermaid CLI 12.2.0 with
  mermaid 12.3.0 and refuses other versions; with them the output is
  byte-identical, so an SVG whose block did not change does not change.
  Moving Mermaid to a newer version is a separate commit that re-renders
  every SVG and changes nothing else (see `docs/internals/README.md`).
- Never run `.specify/scripts/bash/update-agent-context.sh`; it empties
  this file.

## User guide (`docs/user/`)

`docs/user/*.md` is the in-app user guide, compiled into
`AlterneraWeb.UserDocs` at build time and served at `/docs`
(authoring conventions: `docs/user/README.md`). When a change alters a
documented behaviour, a UI surface, a settings field or a tool, update the
page in the same change and bump its `verified:` marker to the current
`version:` in `mix.exs`. A new LiveView page, `<:tab>` or settings group
needs a topic in `UserDocs.Help`, a `<.help_link topic={:…} />` in its
heading and an entry in `UserDocs.Coverage` — the coverage test fails
otherwise. To leave a surface undocumented on purpose, add it to
`Coverage.undocumented/0` with a reason instead; that is the only
sanctioned escape hatch for a surface, and a blacklisted surface that no longer exists
also fails the test. The Observatory and Scenarios/Probes are blacklisted
today (off by default, aimed at whoever runs the proxy's own test
infrastructure), so do not write user-guide pages for them or link to
them. The guide has no screenshots: prose links to the screen it
describes with `[**HTTP**](app:/monitor?monitor_tab=http)` (`{tenant}`
for the current tenant's id), and
`test/alternera_web/user_docs_app_links_test.exs` fails on a link to
a route or tab that does not exist. A plugin's page lives next to its code and is declared with
`use Alternera.Plugin, docs: "…"`; it is a written page with
`section: Pipeline plugins`, served as `plugin-<id>`, and a shipped plugin
needs one or, for a core plugin documented in `pipelines.md`, an entry in `Coverage.plugins_without_page/0`. The five `reference-*` pages are generated from the code: never
edit their output, fix the attribute description, tool description,
feature description or plugin description at the source. Prose says "gate" or "licensing"; only
the badge says "Pro" (a ` [pro]` heading suffix or `licensed:` front
matter). Never run `.specify/scripts/bash/update-agent-context.sh`.

## Connecting to Running Instance
When the Phoenix server is started with `./scripts/start_server.sh iex` (node `alternera@127.0.0.1`, cookie `alternera_secret`), you can connect to it from the same machine and run commands. Start it with the script, not with a hand-typed `iex --name … --cookie alternera_secret`: the script keeps the distribution port on loopback, and without that the port is open on every interface with a cookie that is printed in this repository.

```bash
# Run a command via RPC
elixir --name debug@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" -e ':rpc.call(:"alternera@127.0.0.1", ModuleName, :function_name, [args])'

# Example: Clear the certificate cache
elixir --name debug@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" -e ':rpc.call(:"alternera@127.0.0.1", Alternera.SSL.CertificateManager, :clear_cache, [])'
```

This is useful for running maintenance commands or debugging without restarting the server. Keep the `--erl` flag on such a helper node: for as long as it runs, it too accepts connections with that cookie.

## Spec-Kit Workflow

> **Local workflow, not shipped.** The `.specify/` scripts and templates, the
> `/specify`, `/plan` and `/tasks` commands, and the `specs/` directory they
> write into are all deliberately untracked — they are one maintainer's
> workflow, not a requirement for contributing. The paths below will not exist
> in a fresh clone, and nothing in the project depends on them. Code and docs
> still cite `specs/...` paths in comments; treat those as historical
> references to a spec that is not in the repository.

This project uses spec-kit for structured feature development. Spec-kit provides a systematic approach to feature specification, planning, and task management.

### Feature Development Process
1. **Specify**: Create feature specification using `/specify` command or `.specify/scripts/bash/create-new-feature.sh`
2. **Plan**: Generate implementation plan using `/plan` command
3. **Tasks**: Create actionable tasks using `/tasks` command
4. **Implement**: Execute tasks following TDD principles

### Current Feature
Active feature branch and specifications are tracked in `specs/[feature-number]-[feature-name]/`
Use `.specify/scripts/bash/setup-plan.sh --json` to check current feature context.

Per-feature status is deliberately not recorded in this file. It went stale
faster than it was read — six feature summaries here claimed work was
uncommitted long after it had merged. Ask git what is on a branch. The traps
and decisions each feature produced live next to the code they constrain, in
module documentation, in `docs/internals/` and in the operator docs.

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
`allowed_outbound_protocols` to `[http1]` for the run and restores it, so
the upstream leg is the H2→H1 bridge whatever the tenant allows (before
F14 was fixed, a forward `http://` dial took h2c prior knowledge and 502d
against an H1-only origin). ⚠️ The probe's origin
(`Conformance.ProbeUpstream`) never answers 4xx/5xx by design — a strict origin
made 11 cases score as OUR pass. See `docs/CONFORMANCE_TESTING.md`.
⚠️ The suites FOUND defects; the fixing arc landed on `main` 2026-08-29 (the
`conformance-fixes` branch is merged and deleted — do not look for it): the register is
`docs/CONFORMANCE_FINDINGS.md` (FIXED F1–F38, F24 on 2026-11-15, F14 h2c
prior knowledge on a cleartext upstream on 2026-11-21; nothing open)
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
<!-- phoenix:html and phoenix:liveview usage rules moved to lib/alternera_web/CLAUDE.md
     (loads when working under lib/alternera_web/). Resync them there with:
     mix usage_rules.sync lib/alternera_web/CLAUDE.md phoenix:html phoenix:liveview -->
<!-- usage-rules-end -->
