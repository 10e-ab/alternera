defmodule AlterneraProxy.Plugin do
  @moduledoc """
  The contract every plugin implements. A plugin is a capability a pipeline
  step can use; the step carries the plugin's id and its settings.

  Two ideas shape it. From Plug: settings are prepared once by `init/1` and
  the prepared form is what every request sees. From Livebook Smart Cells: a
  plugin owns its settings, brings the editor for them and registers itself
  under a display name (`AlterneraProxy.Pipelines.PluginRegistry`).

  ## Declaring a plugin

      defmodule AlterneraProxy.Plugins.Rewrite do
        use AlterneraProxy.Plugin,
          id: "rewrite",
          name: "Rewrite",
          description: "Changes the head of the request or of the response.",
          feature: nil
        ...
      end

  `id` is stored in every step that uses the plugin and never changes once
  shipped. `feature` names the licence feature that gates the plugin, or is
  `nil`. `directional: true` says the plugin's settings take a
  `"direction"` (`"request"` or `"response"`): a stored step carries none,
  because the section it sits in is its phase, and the runner injects it
  from the section before `init/1` and `load/1` (`Pipelines.Runner`).
  A `call/3` plugin states what its signature cannot derive with seven
  trait options, each `true` or `false` (the default): `any_phase:` (the
  step runs wherever the walk reaches it, a bodiless body phase included),
  `body_required:` (it runs, to fail, on a body that could not be held),
  `stoppable:` (it stops itself in time, so no watchdog is armed),
  `run_in_task:` (it runs in a task the runner can kill), `body_handles:`
  (a body held in a file reaches it as a handle), `exchange:` (it reads
  the exchange as a whole, beyond its signature) and `writes_url:` (it may
  write the request's URL, `url` and its parts; without it such a write
  fails the step `invalid_result`). The step's phase,
  `neutral?` and `follows?` come from its signature and have no option; a
  step whose signature touches nothing runs in its side's head phase.
  `sdk` is the major version of this contract the plugin was written
  against (`sdk_version/0`). It defaults to the SDK the plugin compiles
  with, for a plugin of the proxy's own. A plugin in another Mix project
  has to name it: the registry refuses a configured plugin that does not,
  or that was written against another major
  (`AlterneraProxy.Pipelines.PluginRegistry.check_configured!/0`).

  Four optional files, each a path relative to the plugin's file, read at
  compile time and embedded in the module: `docs:` the plugin's page of
  the user guide (`user_doc/0`); `guide:` the notes a model reads about
  the plugin's steps (`guide/0`), which the proxy's `get_pipeline_guide`
  serves under the plugin's id after the catalogue's entry;
  `recipes:` whole pipelines with their tests (`recipes/0`), in the
  format `AlterneraProxy.Plugin.Recipes` reads, which the proxy indexes
  under `recipe:<plugin id>/<slug>` and finds by a query beside its own;
  and `migration_guides:` guides for a user bringing an integration from
  another platform (`migration_guides/0`), in the format
  `AlterneraProxy.Plugin.MigrationGuides` reads, which the proxy serves
  under `migrate:<plugin id>/<slug>` and finds by a query naming the
  platform or its vocabulary. A plugin's guide may name the platform it
  is a migration from: the platform is its subject.

  ## Compatibility

  The contract is the plugin model: `call/3`, with `leave/3` for a step
  that holds and `signature/2` for what a schema cannot declare. It changes
  only in ways a plugin written against an earlier minor keeps working
  through:

    * `call/3`'s results (`c:call/3`) are only added to, never removed or
      changed: `{:ok, writes[, summary[, extra]]}`, with `extra` holding
      `outputs` (the step's outputs; a row whose place the step writes
      itself is not written again from them), `directives` (in the request
      head, the keys `Plugin.CallAdapter.directive_keys/0` lists), `calls`
      (a `Provisional.Calls` handle) and `record` (what a step that reaches
      outside did, for a played preview to save), each optional,
      `{:respond, answer, writes[, summary]}`, `{:hold, state[, summary]}` (with `leave/3`), `{:refuse,
      type, message, retry_in_ms}` (with `refuses:`), `{:skip, reason}`,
      `{:return, value}` and a failure (`t:call_failure/0`), whose map
      takes only the keys listed there. Any other result fails the step
      `invalid_result`, and so does a write of a kind the step's signature
      does not write, checked on every result in every mode;
    * `leave/3`'s results are only added to, and so are the
      `Plugin.BodyObserver` callbacks (a new one optional), whose end is
      called once;
    * a `use AlterneraProxy.Plugin` option is only added, and a new one
      defaults to what plugins did before it existed (`directional:`,
      `refuses:`, `previews:`, `streams:` and the trait options
      `any_phase:`, `body_required:`, `stoppable:`, `run_in_task:`,
      `body_handles:`, `exchange:` and `writes_url:` today, each `false` by default;
      `previews:` is `:skip` for a holding plugin and `:enter` for any
      other);
      what the signature derives (the phase, `neutral?`, `follows?`) gets
      no option;
    * the schema keys a `Plugin.Signature` is derived from (`role`, with
      the roles `:location`, `:target`, `:template` and `:targets`, `secrecy`,
      `label_suffix`, `item_label`, `template_label`) are only added to, and so are the
      part entries `Plugin.Signature.part_entry/1` takes;
    * `Plugin.Inputs`' `read/2`, `resolve/2` (by the template's settings
      path) and `with_write/3` keep their arguments and results; a new
      function is added beside them;
    * the `Plugin.Location` kinds are only added to; a read-only kind may
      become writable;
    * a key is only ever added to `t:context/0`, `t:metadata/0` and the view
      (`t:AlterneraProxy.Plugin.Location.view/0`), and none is renamed,
      removed or changes its type. A `call/3` plugin may rely on
      `tenant_id`, `pipeline_id`, `pipeline_name`, `step`, `phase`,
      `time_left_ms` and `dry_run?`, a `body_required:` one on `unheld`
      (why its body was not held, when it was not), one that reaches
      outside (`side_effect?/0`) on `play?` (the preview plays the step:
      it runs for real and returns its `record`), `provisional?` (the
      request phase runs to decide whether the body must be read, and a
      step that acts outside waits for the deciding pass),
      `body_max_bytes` (the pipeline's body limit, 0 for none) and
      `outputs_read` (the step's outputs a later step reads: a list of
      names, `:all`, or nil for none), and a holding one on `owner` and
      `per_call?` besides, and in `leave/3` on `inputs`, the exchange at
      its Close; it reads the exchange through `Plugin.Inputs`,
      never the view itself;
    * a new callback is optional, and its absence means what every plugin
      did before it existed;
    * a plugin's module name is part of its identity: compiled pipelines
      are stored as bytecode that names the module and embeds its prepared
      settings, so renaming the module, or changing the shape `init/1`
      returns, needs a recompile of every tenant's pipelines (a compiled
      module stamps the SDK major it was built under, and the evaluator
      refuses one built under another).

  `Plugin.Shape` and `Plugin.CallAdapter` are the host's, not the
  contract. The phase callbacks (`request/3` and its siblings, the trait
  callbacks, the `stream_*` ones) are what plugins not yet ported to the
  model still use; they go before the first release, the one exception to
  these rules. Anything else that cannot be done within them is a new
  major.

  ## Trust

  A plugin is trusted like a dependency. Its phases run in the exchange's
  own process (or a task of it), with the exchange's view, the tenant's
  variables (names of the secrets, never their values:
  `Pipelines.TenantVars.for_step/1`) and everything the BEAM lets a module
  do. The runner contains a *fault* — a raise, throw or exit is a
  `crashed` failure, a wrong shape an `invalid_result`, a `load/1` that
  raises an unavailable step, a body step over its heap limit a
  `memory_limit`, and a step that runs past `time_left_ms` is stopped: an
  inline step with the process that runs the decision, which then answers
  the request as a `timeout` failure naming the step. That stop is a
  `:kill`: no `after` or `rescue` in the step runs, and a process the
  step linked to itself without trapping exits dies with it, so a step
  that opens something outside the exchange should hold it in a process
  it monitors, as Script's sandbox and Request's call do — but not a
  hostile plugin: a streaming filter has no timeout, and one
  that returns outside its contract ends the forwarder's process. Whoever
  lists a module under `:alternera_proxy, :plugins` vouches for it the way
  they vouch for a dependency in `mix.exs`. A plugin's licensing is the
  proxy's: `feature:` names one of the proxy's own licence features, so a
  plugin from another project is either free (`feature: nil`) or gated by
  a feature the proxy already sells.

  ## Callbacks

  `init/1` runs on every write (to validate) and refuses settings with any
  entry or key it cannot use. It is pure: no database, no licence check, no
  logging of values. Its result must be plain data — the compiler embeds
  the prepared settings in the generated module as a literal, so no pids,
  functions, references or compiled regexes.

  `load/1` prepares settings as stored, when the interpreted pipeline cache
  fills, in the compiler and in the preview. It is lenient where `init/1`
  is strict: it skips the entries or keys it cannot use (one stored before
  a check existed, a value from an older vocabulary) and returns
  `{:ok, opts, skipped}`, `skipped` naming each with the reason, so the
  step's other entries still apply. It refuses only settings with nothing
  usable left. The runner logs every skipped entry and records it on the
  step's outcome (`skipped_entries`). The default calls `init/1` and skips
  nothing; a plugin whose settings hold separable entries overrides it.

  The four phases are optional. `request/3` and `response/3` see the message
  head and return it, changed or not, with optional `directives` (handling
  instructions for the forwarder) and a `summary` for the execution record,
  or `{:skip, reason}` to leave it and be recorded as skipped.
  A phase runs for a step only when the plugin exports it and
  `requirements/1` names it for the step's settings: a forwarder rebuilds a
  response head or holds a body only when some step asks it to, and a
  plugin that works on either side runs on the one its settings pick. The
  default `requirements/1` names `:request` when the plugin exports
  `request/3`, and nothing otherwise. Body phases get the decoded body, and
  only when the forwarder could hold it within the tenant's caps. Their
  context also carries `content_type`: the `Content-Type` header value of
  the message the body belongs to, or nil (as an earlier body step left
  it). A body phase changes no other header, but it may set that one: it
  returns `{:ok, body, summary, %{content_type: value}}`, and the
  forwarder sends the message with `Content-Type: value` in place of the
  one it had (the header's name keeps its case; without one, it is
  added). The runner checks the value (`check_content_type/1`): one that
  is not a valid single header value fails the step and leaves the body
  as it was. Of several steps, the last one to set it wins, and each
  later step's context sees it. `%{}` or a nil `content_type` changes
  nothing.

  ## Answers and failures

  A phase may answer the exchange itself: `{:respond, answer, extras}`,
  `answer` being `%{status, headers, body, content_type}` (headers a list
  of `{name, value}`). The runner checks it (`Runner.check_answer/1`) and
  ends the section: the codec serves the answer instead of contacting the
  upstream (a request phase) or in place of the upstream's response (a
  response phase). A phase may fail on purpose with `{:error, type,
  message}` or `{:error, type, message, status}`: `type` is a slug
  (`Plugin.Error.valid_type?/1`), `status` the status the error asks an
  answer to have. In place of the status, a map `%{status:, target:,
  outputs:, header_vars:}` also names what in the request the error is
  about (`error.target`, a Fail step's `error_target`) and hands the
  error what the step's To rows selected
  from the result that failed (`error.outputs`,
  `Plugin.Targets.selected/2`) and the marks of those a header row
  selected; a failed step still writes nothing. `on_purpose: true` marks
  an error the pipeline's author raised (a Fail step, a script's
  `fail(...)`): the error answer passes its message and status on to the
  client (`Pipelines.ErrorAnswer`). `outbound_us` is the time
  the step waited on calls outside the proxy before it failed, which stays
  outbound pipeline time (`Pipelines.StepOutcomes.outbound_time/1`), and
  `calls` the calls it made (each a map, as a Request step's summary
  lists them), which stay on the failed step's summary.
  `retry_after_ms` is when a refused call may try again (a throttle's or
  a circuit breaker's): the error answer's `Retry-After`. A phase may end the walk
  with a value, `{:return, value}` (`Plugins.Return`): the result of the
  call the pipeline runs in, or the end of its side outside one.

  `AlterneraProxy.Pipelines.Runner` is the only caller of the phases. It
  catches around each call, so a plugin may raise, throw or exit: that is
  a failure of type `crashed`, and a result outside the contract
  (`{:halt, …}` included) one of type `invalid_result`. A failure is
  logged with the pipeline, the step and the exchange and recorded; what
  happens next is the step's error policy (`fail`, the default, ends the
  exchange's steps; `continue` goes on with the message as it was). A
  `load/1` that raises, throws or exits makes its step unavailable: logged,
  never run, and the pipeline's other steps still run and compile.

  The context of every phase carries `:section` (`:flow` or `:on_error`),
  `:side` (`:request` above the flow's pivot and in a flow without one,
  `:response` below it; On error's is the side of the error it handles),
  `:path` (the step's place in the tree),
  `:time_left_ms` (the step's timeout or the pipeline's budget left,
  whichever is less), `:call_depth`, `:body_max_bytes` (the step's
  pipeline's body limit, 0 for none, nil when it sets none), `:error`
  (the error a catch or On error handles, else nil) and `:provisional?` (true while the request
  phase runs on the head only to decide whether the body must be read; a
  step with effects outside the exchange returns `needs_body: true` in its
  summary instead of acting, and runs in the pass that decides,
  `Pipelines.BodyMatch.body_needed?/1`). `:body_held?` is true when a
  `streams: true` plugin's `call/3` runs on a body held whole, which the
  adapter feeds through its filter (no cap per piece is needed there).
  `:dry_run?` is true in a preview
  (`Pipelines.Preview`): a step with effects outside the exchange (a call)
  describes them in its summary and does not act. `:exchange_request` and
  `:plugin` are the host's, not the step's to read: the exchange's request
  head, which `Plugin.Provisional.Outbound` takes a call's parent exchange,
  trace and secret token from, `Plugin.Provisional.Credentials` a token
  fetch's trace and `Plugin.Provisional.Identity` the sign-in, whether or
  not the step uses the exchange (a
  step reads the exchange through `:view`, `exchange?/1`), and the module
  whose step runs, the only plugin whose upstream its calls may reach.

  Three optional callbacks describe a plugin to the runner and the editor:
  `any_phase?/1` (the step answers or fails where the walk reaches it: in
  a catch or On error it runs in whichever phase the error happened in;
  Respond and Fail), `neutral?/1` (the step reads no body and writes only
  the exchange's variables, so it can run in either phase of its side: in
  a choice that waits for the body it runs in the body phase, in a catch or
  On error in the phase of the error, in a called pipeline in the phase
  the Call step first runs in; Script, Transform and Request with such
  settings), `stoppable?/1` (the step stops itself at `time_left_ms` and
  fails with `timeout` as an ordinary step failure, so its error policy,
  a try and On error apply: Script, Call, For each and Request. Any other
  step is stopped at its time left by a kill of the process running the
  decision, which fails the request with `timeout` naming the step and
  runs no policy or handler. The catalogue asks with `%{}` for the
  options, since it has no prepared settings: the answer must not depend
  on them), `calls/1` (the pipelines the step calls, for the editor's
  cycle note) and `run_in_task?/1` (the step waits on I/O: the runner runs
  it in a task of its own and kills the task at the step's time left, so
  the step is stopped, not waited for; the Request step).

  `body_handles?/1` (optional, false when absent) says the step takes the
  bodies as the runner holds them, `Plugin.Body` handles in memory or
  in a file, instead of binaries: its body phase gets the body as a
  handle, its view's bodies are handles, and `Plugin.Location.read/2`
  hands back a whole body held in a file as it is (a path reads it, at
  most 16 MiB). The step may return the handle it got, unchanged. The
  Request step says it, so a large source is sent from its file and never
  read into the step's memory. Every other step gets binaries.

  ## Outputs and the To list

  `outputs/0` (default `[]`) registers the values one run of the
  plugin's steps can produce (`t:output/0`): a name, a label and a
  description for the editor and the APIs, a kind, whether it takes a
  key (a set of named values, headers, from which a row picks one) and
  which output is the default. A step's settings say which of them go
  where in `"targets"`, its To list (`Plugin.Targets`); a single
  `"target"`, the shape every step had before, is one row of the
  default output. `Pipelines.Catalogue` publishes the registration, so
  the editor offers only outputs the plugin registered. Return
  `Plugin.Targets.parse/4`'s refusal after your plugin's name
  (`Store: To row 2 (body): …`): the editor reads the row back
  (`Plugin.Targets.row_error/1`, on `Plugin.RowError`) and shows the
  reason at that row. A refusal of a row of another list of yours reads
  the same way, `<Plugin name>: <label> N: reason`, for your editor to
  place with `Plugin.Editor.RowErrors`.

  `output_keys/1` (optional, no keys known when absent) names, for a
  step's stored settings, the keys a keyed output is known to carry:
  `%{"outputs" => ["order_id", "priority"]}` for a script that sets them.
  The editor of a later step offers them when it reads that output; a
  key it does not list can still be typed, so the answer may be partial.

  ## A step's error policy

  A step stores its error policy as `on_error`, `"fail"` or `"continue"`
  (go on); one that stores none fails. `on_error/0` (optional, `:fail`
  when absent) is the policy a new step of the plugin starts with, which
  the editors store with it: a plugin whose failures are routine, such as
  a value that is not there, answers `:continue`. A step stored without
  one still fails, so changing the answer never changes a saved step.

  ## Steps that reach outside

  `side_effect?/0` (optional, false when absent) says the plugin's steps
  act outside the proxy: a call, a query. The editor marks such a plugin,
  and its step can be **played** in the preview: run for real, once, with
  the inputs the preview has at that point, its output saved on the
  pipeline (`pipelines.step_outputs`) and fed back into later previews in
  place of the dry run's empty answer (`Pipelines.Runner`,
  `Pipelines.Preview`). Such a plugin follows three conventions the
  runner reads without knowing what the step does:

    * its summary carries `:fingerprint`, a string naming the resolved
      call (`"hmac-sha256:" <> hex`, `Pipelines.SavedStepOutputs.fingerprint/1`), in the dry run and in the real run alike
      and computed from the same values, so a saved output whose call no
      longer resolves the same is marked stale. A dry run may add `:call`,
      `%{method, url}`, which the preview compares with the saved call's
      to say what changed;
    * its real run's extras carry `:record`, a JSON-ready copy of what it
      did (for a call: the request as sent and the response as it came),
      saved with the output and shown in the preview;
    * the output a later preview reuses is its `writes`, nothing else.

  `replay_recorded/2` (optional) builds the same from what live traffic
  recorded: given the prepared settings and the exchange the step's real
  run recorded, `{:ok, writes, summary, record}` or `{:error, reason}`.
  The editor offers "Use the recorded call" only for a plugin that has it.

  `sides/0` names where a step of the plugin may stand: `:request` (above
  the flow's pivot, or anywhere in a flow without one), `:response` (below
  the pivot) and `:on_error`; the default is all three. The two pivot
  plugins say `[:pivot]`: where they stand is `Pipelines.Flow`'s rule. A write that
  places a step elsewhere is refused (`Pipelines.FlowCheck`), the editor
  offers the plugin only there, and `Pipelines.Catalogue` reports it to
  the APIs.

  `body_required?/1` (optional, false when absent) says a body step cannot
  be left out: when the codec cannot hold the body (body transformations
  off, over the cap, a coding it cannot decode) the step still runs, with
  an empty body and `:unheld` (the reason) in its context, and fails;
  any other body step is recorded as skipped (`Runner.run_body/6`).

  ## The exchange

  A step that reads or writes other places of the exchange than the
  message its phase hands it (a source and a target, `Plugin.Location`)
  says so with `exchange?/1` for its prepared settings; the default is
  false. Only then does its context carry `:view`, the
  `t:AlterneraProxy.Plugin.Location.view/0` of the exchange as the earlier
  steps left it: the request (as forwarded, in the later phases), the
  response head, the bodies the forwarder holds and the exchange's
  variables. The step reads its source with `Location.read/2` and returns
  what it writes as `writes` in its extras, `[{location, value}]`, in
  order. The runner writes them (`Location.write/3`) after the phase's own
  result, and refuses a location the phase's direction may not write
  (`Location.allowed/3`): any refused or failing write fails the step and
  undoes its whole result. A `nil` value writes nothing. Variables are the
  exchange's: set in one phase, they are in every later step's view.

  A step also returns what it produced as `values` in its extras, output
  name to value (`%{"body" => …, "status" => 200, "headers" => %{…}}`), its
  outputs whether or not a To row takes them. The runner keeps them in the
  exchange under the step's id (`Plugin.StepOutputs`), for the later
  steps of the same pipeline to read: the view's `:steps` (the current
  pipeline's outputs, by step id), `{"in": "steps"}` locations,
  `${steps.<id>.<output>}` templates and `step` conditions. It keeps a
  `body` and `outputs` only when a later step reads them, and fails the
  step with `step_output_too_large` when one is over the variable cap.

  `follows?/1` (optional, false when absent) says a step reads a step
  output or a variable, never its own body, and writes only exchange-level data
  (variables) or, in an Implementation of own steps, the response it
  makes, which is sent only when the request side ends: placed after a
  body step it runs in the body phase, right after it, so it sees what
  that step produced (`Pipelines.Runner`'s phase rule). Without it a head
  step runs in the head phase, before every body step of its side.

  A response step that reads the request body says so with the optional
  `keeps_request_body?/1`: the forwarder then keeps the request body, as
  forwarded, until the response (`Pipelines.Runner.keep_request_body?/1`),
  and the view of the response phases carries it. Without one, the
  response phases' view has no request body.

  ## Streaming steps

  A body step normally gets the whole body, so the forwarder holds it
  until the steps ran. `streams?/1` (optional) says a step can work on the
  body as it passes instead: `true`, or `{:holds, reason}`, a short reason
  the editor and the validation output show; a plugin that does not
  export it holds, `"not streamable"` (`streams/2`). A step that answers
  `true` is a filter of three callbacks, run in the forwarder's own process
  in the order the steps are walked, each one's output the next one's
  input:

    * `stream_init(opts, context)`: once, before the first byte, with the
      context a body step gets (`content_type`, the view for an
      `exchange?/1` step without its bodies, tenant variables). Returns
      `{:ok, first, state}`, `first` the iodata to send before the body
      (`[]` for nothing), `{:ok, first, state, %{content_type: value}}` to
      send the message with that `Content-Type` (checked as a body phase's
      is), or `{:skip, reason}` to take no part.
    * `stream_chunk(chunk, state)`: for each piece of the decoded body, of
      whatever size the socket or the frame gave; returns `{:ok, out,
      state}`.
    * `stream_finish(state)`: after the last piece; returns `{:ok, last,
      summary}`, `summary` what the step's outcome records.
    * `stream_abort(reason, state)` (optional): the stream ended before
      `stream_finish/1`, for `reason` (a filter that failed, a client gone,
      an upstream that broke off), so the filter frees what it holds. It
      is called at most once, and never after a `stream_finish/1` that
      answered `:ok` or a skip (one that failed is aborted with
      `"failed"`); nothing depends on it: one that raises is logged.

  `stream_chunk/2` and `stream_finish/1` may also return `{:error, type,
  message}` when the filter cannot go on: `malformed_body` for a body
  that turns out to be one it cannot read (JSON that breaks off partway),
  which the side that sent it is blamed for, any other type for the step's
  own failure (a Script's `each` that raised). The step fails with that
  error, as a held step does; what went out cannot be taken back, so the
  codec ends the body where it is and records the step failed
  (`Pipelines.Runner.stream_failed/2`). A filter decides what it can
  before it sends anything (a body that is not the shape it maps goes on
  as it came). Any other return crashes the forwarder's process.

  A side's body streams only when every step the walk reaches in its body
  phase streams (`Pipelines.Runner.plan_body/3`); otherwise it is held as
  before and each step runs its `request_body/3` / `response_body/3`, so a
  streaming plugin implements those too (the preview always runs them).

  `settings_schema/0` describes the settings `init/1` takes, as plain data
  (`t:schema_field/0`): the `reference-plugins` page of the user guide is
  generated from it. Build it from the constants `init/1` checks against,
  so the two cannot drift; a test per plugin holds them together. A plugin
  that does not define it describes no settings (`[]`).

  ## Tenant variables

  A setting may reference the tenant's variables
  (`Pipelines.TenantVars`): `{{NAME}}` for a plain one,
  `{{secret.NAME}}` for a secret. The optional `templates/1` lists, for
  the stored settings, every text that takes references, each with the
  kind the setting allows: `:secret` (both kinds: a value that leaves the
  proxy toward the upstream) or `:plain` (plain only: a value that goes to
  the client or into an error). The save checks those texts, the runner
  loads the tenant's variables for a step only when they reference one,
  and puts them in the context as `:tenant_vars` (and on the view as
  `tenant_vars`, for `Plugin.Template.resolve/3`). A step that reads
  variables by a name it only knows when it runs (a script's
  `tenant.var/1`) says so with the optional `tenant_vars?/1`.

  The optional `exchange_templates/1` lists, for the stored settings, the
  texts the step resolves with `Plugin.Template.resolve/3`, each with a
  label naming where it is (`"Set value 2"`, `"header X-Env"`). The save
  refuses one holding a `${…}` no template knows (`Plugin.Template.check/1`)
  in a step it writes, with that label in front of the message; a stored
  step keeps loading and running as it is. A text the step passes on as
  it is besides (a body, which may carry JavaScript's own `${…}`) is left
  out.

  ## The errors a step raises

  The optional `raises/1` lists, for the stored settings, the error
  types a step of the plugin can fail with by itself (`t:raises/0`), so
  the editor can show On error what may arrive there and a try's catch
  what it may match. It names the plugin's own types and the ones it
  passes on (a Request step's `connection`, `tls`, `timeout`); the
  runner's types any step can fail with (`crashed`, `timeout` at the
  step's time, `unresolved_variable` for a setting `templates/1` lists)
  are added by the proxy and need not be listed. `:others` says the step
  may fail with types the settings do not show (a script's `fail(...)`
  with a computed type, a called pipeline's). A plugin without it is
  shown as raising types of its own, unnamed.

  A plain reference resolves when the phase runs, never in `init/1` or
  `load/1`. A secret reference is checked then and left as written: no
  step ever sees a secret's value, which goes in where the request is
  written to a socket (`Pipelines.WireSecrets`). A reference that does
  not resolve raises `Plugin.UnresolvedVariableError`; the runner
  fails the step with type `unresolved_variable`.

  ## Reserved

  `{:halt, response, extras}`, a WebSocket-message phase and plugins not
  compiled into the release are not part of the contract. The runner
  treats a halt as an invalid result: answering is `{:respond, …}`.
  """

  @typedoc "A step's settings as stored: string keys, JSON-safe."
  @type settings :: map()

  @typedoc "Settings prepared by `init/1`. Plain data only."
  @type opts :: term()

  @type phase :: :request | :response | :request_body | :response_body

  @type context :: %{
          required(:tenant_id) => String.t() | nil,
          required(:pipeline_id) => String.t() | nil,
          required(:pipeline_name) => String.t() | nil,
          required(:step) => String.t(),
          required(:phase) => phase(),
          optional(:path) => String.t(),
          optional(:section) => :flow | :on_error,
          optional(:side) => :request | :response,
          optional(:time_left_ms) => pos_integer(),
          optional(:call_depth) => non_neg_integer(),
          optional(:body_max_bytes) => non_neg_integer() | nil,
          optional(:provisional?) => boolean(),
          optional(:dry_run?) => boolean(),
          optional(:play?) => boolean(),
          optional(:outputs_read) => :all | [String.t()] | nil,
          optional(:unheld) => String.t(),
          optional(:directives) => directives(),
          optional(:error) => struct() | nil,
          optional(:content_type) => String.t() | nil,
          optional(:view) => AlterneraProxy.Plugin.Location.view(),
          optional(:exchange_request) => map() | nil,
          optional(:plugin) => module() | nil,
          optional(:body_held?) => boolean()
        }

  @typedoc "Handling instructions for the forwarder. Earliest step wins per key."
  @type directives :: %{
          optional(:retry_policy) => :disabled | :safe | :idempotent | :all_methods,
          optional(:timeout_ms) => pos_integer(),
          optional(:protocol_preference) => :http1 | :http2,
          optional(:spool_threshold_bytes) => pos_integer(),
          optional(:large_body_recording) => :spill_to_file | :truncate
        }

  @typedoc "Locations a step writes besides its phase's message (see \"The exchange\")."
  @type writes :: [{AlterneraProxy.Plugin.Location.t(), term()}]

  @type extras :: %{
          optional(:directives) => directives(),
          optional(:summary) => map(),
          optional(:writes) => writes(),
          optional(:values) => %{String.t() => term()}
        }

  @typedoc """
  An answer a step gives the exchange (`{:respond, answer, extras}`): its
  body a binary or a file (`Plugin.Body`, which the door streams and
  releases), and trailers sent after it.
  """
  @type answer :: %{
          required(:status) => 100..599,
          optional(:headers) => [{String.t(), String.t()}],
          optional(:body) => binary() | AlterneraProxy.Plugin.Body.t(),
          optional(:trailers) => [{String.t(), String.t()}],
          optional(:content_type) => String.t() | nil
        }

  @type failure ::
          {:error, atom() | String.t(), String.t()}
          | {:error, atom() | String.t(), String.t(), 100..599}
          | {:error, atom() | String.t(), String.t(),
             %{
               optional(:status) => 100..599 | nil,
               optional(:target) => String.t() | nil,
               optional(:on_purpose) => boolean(),
               optional(:outputs) => map(),
               optional(:header_vars) => map(),
               optional(:request) => map(),
               optional(:response) => map(),
               optional(:outbound_us) => non_neg_integer(),
               optional(:calls) => [map()],
               optional(:retry_after_ms) => pos_integer() | nil
             }}

  @typedoc """
  How a `call/3` step fails: a type (`Pipelines.Runner.Error`'s, or the
  plugin's own) and a message, and with a map only these keys:
  `status`, the HTTP status the error answer takes (100..599);
  `outputs`, the step's outputs (`t:outputs/0`), which its To rows pick
  from for the error's `outputs` (`${error.outputs.…}`); `target`, what in
  the request the error is about (`error.target`, the error answer's
  `target`; text, nil for none, from Fail); and `on_purpose: true`, an
  error the pipeline's author raised, whose message and status the error
  answer passes on to the client (from Fail); and `outbound_us`, the µs
  the step waited on a service outside the proxy before it failed (from
  Authorize's token fetch). Each later key lands with
  the first plugin that needs it, listed here then; any other key, and
  any other shape, fails the step `invalid_result` (`Plugin.CallAdapter`).
  """
  @type call_failure ::
          {:error, atom() | String.t(), String.t()}
          | {:error, atom() | String.t(), String.t(),
             %{
               optional(:status) => 100..599,
               optional(:outputs) => outputs(),
               optional(:target) => String.t() | nil,
               optional(:on_purpose) => true,
               optional(:outbound_us) => non_neg_integer(),
               optional(:header_vars) => %{String.t() => String.t()},
               optional(:request) => map(),
               optional(:response) => map(),
               optional(:calls) => [map()],
               optional(:retry_after_ms) => non_neg_integer() | nil
             }}

  @typedoc """
  A `call/3` step's outputs: each name one its `outputs/0` registers, with
  the value this run produced (a keyed output's value is a map of key to
  value). The runner keeps them as `steps.<id>.*`, and the step's To list
  (`Plugin.Targets`, a schema field with `role: :targets`) writes them
  where its rows say, after the step's own writes.
  """
  @type outputs :: %{String.t() => term()}

  @typedoc """
  The results of a step that opens the rest of the exchange and of its
  Close. `{:hold, held}`, in Before: the step holds `held`, a term of its
  own, until its Close in After or the end of the exchange gives it back
  through `c:AlterneraProxy.Plugin.Provisional.Hold.release/3`; the
  three-element form adds a summary to the step's outcome (`held: true`
  without one). `{:skip_to_after, type, message, refusal}`, in Before: the
  step refused, the exchange is answered with the refusal's error answer
  (`refusal` carries `status` and `retry_after_ms`) and After runs from
  below the step's Close. `{:release, of}`, in After, is the Close's
  (`Plugins.Close`): give back what step `of` holds. The runner carries
  them out (`Pipelines.Runner`'s `held/3`, `skipped_to_after/5`,
  `released/3`).
  """
  @type exchange_guard_result ::
          {:hold, term()}
          | {:hold, term(), map()}
          | {:release, String.t()}
          | {:skip_to_after, atom() | String.t(), String.t(), map()}

  @typedoc """
  What `raises/1` answers: error types (slugs, `Plugin.Error.valid_type?/1`),
  and `:others` when the step may fail with types its settings do not name.
  """
  @type raises :: [String.t() | :others]

  @type head_result ::
          {:cont, map()}
          | {:cont, map(), extras()}
          | {:skip, atom() | String.t()}
          | {:respond, answer(), extras()}
          | {:return, term()}
          | exchange_guard_result()
          | failure()
  @typedoc "What a body phase may change besides the body."
  @type body_extras :: %{
          optional(:content_type) => String.t() | nil,
          optional(:writes) => writes(),
          optional(:values) => %{String.t() => term()}
        }

  @type body_result ::
          {:ok, binary(), map()}
          | {:ok, binary(), map(), body_extras()}
          | {:skip, atom() | String.t()}
          | {:skip, atom() | String.t(), %{content_type: String.t()}}
          | {:respond, answer(), map()}
          | {:return, term()}
          | failure()

  @type metadata :: %{
          required(:id) => String.t(),
          required(:name) => String.t(),
          required(:description) => String.t(),
          required(:feature) => atom() | nil,
          optional(:directional) => boolean(),
          optional(:sdk) => pos_integer(),
          optional(:sdk_pinned?) => boolean()
        }

  @typedoc """
  What `editor/0` names: `{:builtin, id}` for one of the step editors the
  proxy's web layer holds (`:transform`, `:script`, …), which it maps to
  the LiveComponent so that no plugin names a web module; or the plugin's
  own LiveComponent module, for a plugin that brings its editor
  (`AlterneraProxy.Plugin.Editor`). A constant: the registry reads it at
  boot to check it, the editor each time a step is drawn.
  """
  @type editor :: {:builtin, atom()} | module()

  @typedoc """
  One settings key a plugin takes, for the generated reference.

    * `key` — the stored key.
    * `type` — `:enum` (one of `values`), `:integer` (within `range`,
      inclusive), `:string`, `:boolean`, `:map` (an object of names to
      values) or `:list` (of `item`).
    * `required` — whether `init/1` refuses the settings without it.
    * `values` — the values an `:enum` takes.
    * `aliases` — other spellings an `:enum` accepts, each to the value it
      is read as (an older vocabulary).
    * `range` — `{min, max}` of an `:integer`.
    * `item` — what a `:list` holds: `:string`, objects told apart by
      one key (`t:schema_variants/0`), or objects all of one shape
      (`%{fields: [schema_field]}`).
  """
  @type schema_field :: %{
          required(:key) => String.t(),
          required(:type) => :enum | :integer | :string | :boolean | :map | :list,
          required(:required) => boolean(),
          required(:description) => String.t(),
          optional(:values) => [String.t()],
          optional(:aliases) => %{String.t() => String.t()},
          optional(:range) => {integer(), integer()},
          optional(:item) => :string | schema_variants() | %{fields: [schema_field()]}
        }

  @typedoc """
  A value the plugin's steps can produce (`outputs/0`). `kind` says what
  the value is, which bounds where a row may write it
  (`Plugin.Targets`): `:body` a body, `:status` a status code,
  `:headers` a head's headers (lower-cased names to values), `:value`
  anything else. `keyed?` says a row may pick one named value of it
  (`"key"`); `default?` marks the output a single `"target"` writes.
  """
  @type output :: %{
          required(:name) => String.t(),
          required(:label) => String.t(),
          required(:description) => String.t(),
          required(:kind) => :body | :status | :headers | :value,
          required(:keyed?) => boolean(),
          required(:default?) => boolean()
        }

  @typedoc """
  The objects of a list, told apart by the value of their `tag` key
  (`"type"`, `"action"`). Each variant has its own fields besides the tag;
  `only` limits it to settings whose other keys hold one of the listed
  values (`%{"direction" => ["request"]}`), and is absent when the variant
  is always taken.
  """
  @type schema_variants :: %{
          tag: String.t(),
          variants: [
            %{
              required(:value) => String.t(),
              required(:description) => String.t(),
              required(:fields) => [schema_field()],
              optional(:only) => %{String.t() => [String.t()]}
            }
          ]
        }

  @callback __plugin__() :: metadata()
  # The plugin's page of the user guide as Markdown, or nil. `docs:` on
  # `use AlterneraProxy.Plugin`, a path relative to the plugin's file, embeds
  # it here (`AlterneraProxyWeb.UserDocs.PluginPages`).
  @callback user_doc() :: String.t() | nil
  # The notes a model reads about the plugin's steps, or nil: `guide:` on
  # `use AlterneraProxy.Plugin` (`AlterneraProxy.Mcp.PipelineGuide`).
  @callback guide() :: String.t() | nil
  # The plugin's recipes file, or nil: `recipes:` on `use
  # AlterneraProxy.Plugin` (`AlterneraProxy.Plugin.Recipes`,
  # `AlterneraProxy.Pipelines.RecipeIndex`).
  @callback recipes() :: String.t() | nil
  # The plugin's migration guides file, or nil: `migration_guides:` on
  # `use AlterneraProxy.Plugin` (`AlterneraProxy.Plugin.MigrationGuides`).
  @callback migration_guides() :: String.t() | nil
  @callback init(settings()) :: {:ok, opts()} | {:error, [String.t()]}
  @callback load(settings()) :: {:ok, opts(), skipped :: [String.t()]} | {:error, [String.t()]}
  @callback requirements(opts()) :: [phase()]
  @callback request(map(), opts(), context()) :: head_result()
  @callback response(map(), opts(), context()) :: head_result()
  @callback request_body(binary(), opts(), context()) :: body_result()
  @callback response_body(binary(), opts(), context()) :: body_result()
  # The step editor for the plugin's settings (`t:editor/0`).
  @callback editor() :: editor()
  @callback describe(settings()) :: String.t()
  @callback settings_schema() :: [schema_field()]
  @callback exchange?(opts()) :: boolean()
  @callback keeps_request_body?(opts()) :: boolean()
  @callback any_phase?(opts()) :: boolean()
  @callback neutral?(opts()) :: boolean()
  @callback follows?(opts()) :: boolean()
  @callback stoppable?(opts()) :: boolean()
  @callback calls(opts()) :: [String.t()]
  @callback sides() :: [:request | :response | :on_error | :pivot]
  @callback body_required?(opts()) :: boolean()
  @callback run_in_task?(opts()) :: boolean()
  @callback body_handles?(opts()) :: boolean()
  @callback streams?(opts()) :: true | {:holds, String.t()}
  @callback stream_init(opts(), context()) ::
              {:ok, iodata(), term()}
              | {:ok, iodata(), term(), %{content_type: String.t()}}
              | {:skip, atom() | String.t()}
  @callback stream_chunk(binary(), term()) ::
              {:ok, iodata(), term()} | {:error, atom() | String.t(), String.t()}
  @callback stream_finish(term()) ::
              {:ok, iodata(), map()} | {:error, atom() | String.t(), String.t()}
  @callback stream_abort(reason :: String.t(), term()) :: :ok
  @callback side_effect?() :: boolean()
  @callback replay_recorded(opts(), exchange :: map()) ::
              {:ok, [{map(), term()}], map(), map()} | {:error, String.t()}
  @callback templates(settings()) :: [{String.t(), :plain | :secret}]
  @callback exchange_templates(settings()) :: [{label :: String.t(), text :: String.t()}]
  @callback tenant_vars?(opts()) :: boolean()
  @callback outputs() :: [output()]
  @callback raises(settings()) :: raises()
  @callback output_keys(settings()) :: %{String.t() => [String.t()]}
  @callback on_error() :: :fail | :continue
  @doc """
  The step's work, inputs in and writes out (`Plugin.CallAdapter`): it reads
  through `Plugin.Inputs` and returns the `{location, value}` pairs the
  runner writes, an answer, a hold (a plugin with `leave/3`) or a refusal
  (one of the types `refuses:` declares). A plugin that defines it gets its
  phase, and the callbacks its `Plugin.Signature` answers, from `use
  AlterneraProxy.Plugin`, and may define none of them.
  """
  @callback call(AlterneraProxy.Plugin.Inputs.t(), opts(), context()) ::
              {:ok, writes()}
              | {:ok, writes(), map()}
              | {:ok, writes(), map(),
                 %{optional(:outputs) => outputs(), optional(:directives) => map()}}
              | {:respond, answer(), writes()}
              | {:respond, answer(), writes(), map()}
              | {:hold, term()}
              | {:hold, term(), map()}
              | {:refuse, String.t(), String.t(), pos_integer() | nil}
              | {:skip, atom() | String.t()}
              | {:return, term()}
              | call_failure()

  @doc """
  What a plugin adds to its derived `Plugin.Signature` for these stored
  settings (`Plugin.Signature.extend/2` checks it): reads, writes and
  templates its schema cannot name, a write it can name only at run time as
  a part entry (`Plugin.Signature.part_entry/1`). It never removes what the
  schema's roles declare and never changes the direction; the phase follows
  from the result. Optional: without it the signature is the derived one.
  """
  @callback signature(settings(), AlterneraProxy.Plugin.Signature.t()) ::
              AlterneraProxy.Plugin.Signature.t()

  @doc """
  What `call/3` held, given back exactly once with how the exchange ended,
  at the step's Close in After (`Plugin.CallAdapter`); `{:observe_body,
  {module, state}, summary}` asks to see the response body as it leaves,
  `module` a `Plugin.BodyObserver`. At the Close it may write the
  response's headers besides (`{:ok, writes, summary}`, `{:observe_body,
  observer, writes, summary}`), of the kinds its signature writes, after
  the observer saw the head; a write of another kind is logged and dropped
  with the others, and a hold given back anywhere else writes nothing. The context's `inputs` reads the
  exchange as it stands at the Close (the response head, the request, the
  variables), over the step's signature; a hold given back where the
  exchange ended before its Close reads an empty exchange.
  A plugin that defines it holds: its step stands in Before and runs in the
  request head.
  """
  @callback leave(term(), AlterneraProxy.Plugin.Provisional.Hold.outcome(), map()) ::
              :ok
              | {:ok, map()}
              | {:ok, writes(), map()}
              | {:observe_body, {module(), term()}, map()}
              | {:observe_body, {module(), term()}, writes(), map()}

  @optional_callbacks call: 3,
                      leave: 3,
                      signature: 2,
                      body_required?: 1,
                      request: 3,
                      response: 3,
                      request_body: 3,
                      response_body: 3,
                      keeps_request_body?: 1,
                      any_phase?: 1,
                      neutral?: 1,
                      follows?: 1,
                      stoppable?: 1,
                      calls: 1,
                      run_in_task?: 1,
                      body_handles?: 1,
                      streams?: 1,
                      stream_init: 2,
                      stream_chunk: 2,
                      stream_finish: 1,
                      stream_abort: 2,
                      replay_recorded: 2,
                      templates: 1,
                      exchange_templates: 1,
                      tenant_vars?: 1,
                      raises: 1,
                      output_keys: 1,
                      on_error: 0

  alias AlterneraProxy.Plugin.MigrationGuides
  alias AlterneraProxy.Plugin.Recipes

  # The major version of this contract. Bumped only for a change the
  # "Compatibility" rules above do not allow; every other change is a minor
  # and needs no bump.
  @sdk_version 1

  @doc "The major version of the plugin contract this SDK implements."
  @spec sdk_version() :: pos_integer()
  def sdk_version, do: @sdk_version

  defmacro __using__(opts) do
    id = Keyword.fetch!(opts, :id)
    name = Keyword.fetch!(opts, :name)
    description = Keyword.fetch!(opts, :description)
    feature = Keyword.get(opts, :feature)
    directional = Keyword.get(opts, :directional, false)
    refuses = Keyword.get(opts, :refuses, quote(do: %{}))
    previews = Keyword.get(opts, :previews)

    unless previews in [nil, :skip, :enter] do
      raise ArgumentError, "use AlterneraProxy.Plugin: previews: is :skip or :enter"
    end

    streams = Keyword.get(opts, :streams, false)
    sdk = Keyword.get(opts, :sdk, @sdk_version)

    unless is_integer(sdk) and sdk > 0 do
      raise ArgumentError, "use AlterneraProxy.Plugin: sdk: must be a positive integer major"
    end

    traits = traits!(opts)

    # Each file is read once, here, and embedded: a plugin from another Mix
    # project carries its texts in its module, with no file at run time.
    files =
      for {option, function} <- [
            docs: :user_doc,
            guide: :guide,
            recipes: :recipes,
            migration_guides: :migration_guides
          ],
          relative = Keyword.get(opts, option) do
        path = Path.expand(relative, Path.dirname(__CALLER__.file))
        text = read_file!(path, option)

        quote do
          @external_resource unquote(path)
          @impl AlterneraProxy.Plugin
          def unquote(function)(), do: unquote(text)
        end
      end

    quote do
      unquote_splicing(files)

      @behaviour AlterneraProxy.Plugin
      @before_compile AlterneraProxy.Plugin
      @alternera_plugin_directional unquote(directional)
      @alternera_plugin_refuses unquote(refuses)
      @alternera_plugin_previews unquote(previews)
      @alternera_plugin_streams unquote(streams)
      @alternera_plugin_traits unquote(Macro.escape(traits))

      @impl AlterneraProxy.Plugin
      def __plugin__ do
        %{
          id: unquote(id),
          name: unquote(name),
          description: unquote(description),
          feature: unquote(feature),
          directional: unquote(directional),
          sdk: unquote(sdk),
          sdk_pinned?: unquote(Keyword.has_key?(opts, :sdk))
        }
      end
    end
  end

  @trait_options [
    any_phase: :any_phase?,
    body_required: :body_required?,
    stoppable: :stoppable?,
    run_in_task: :run_in_task?,
    body_handles: :body_handles?,
    exchange: :exchange?,
    writes_url: :writes_url?
  ]

  @doc false
  # The trait options a `call/3` plugin declares, by the name `Plugin.Shape`
  # answers them under (`any_phase:` is `:any_phase?`). Each is a literal
  # boolean and defaults to false; only the ones set to true are kept.
  def trait_options, do: @trait_options

  defp traits!(opts) do
    for {option, flag} <- @trait_options,
        Keyword.has_key?(opts, option),
        trait!(option, Keyword.fetch!(opts, option)),
        into: %{},
        do: {flag, true}
  end

  defp trait!(_option, value) when is_boolean(value), do: value

  defp trait!(option, other) do
    raise ArgumentError,
          "use AlterneraProxy.Plugin: #{option}: must be true or false, not #{Macro.to_string(other)}"
  end

  # A recipes or migration guides file that the proxy could not index
  # stops the build here, naming the entry, rather than at the first search.
  @doc false
  def read_file!(path, option) do
    text = File.read!(path)

    problems =
      case option do
        :recipes -> Recipes.problems(text)
        :migration_guides -> MigrationGuides.problems(text)
        _other -> []
      end

    if problems != [] do
      raise ArgumentError,
            "use AlterneraProxy.Plugin: #{option}: #{path}: " <> Enum.join(problems, "; ")
    end

    text
  end

  @doc """
  Whether a step of `module` with `opts` streams its body (`streams?/1`):
  `true`, or `{:holds, reason}`; `{:holds, "not streamable"}` for a plugin
  that does not say.
  """
  @spec streams(module(), map()) :: true | {:holds, String.t()}
  def streams(module, opts) do
    if function_exported?(module, :streams?, 1),
      do: module.streams?(opts),
      else: {:holds, "not streamable"}
  end

  @max_content_type_bytes 256

  @doc """
  Checks a `Content-Type` value a body phase sets: a non-empty string of
  at most #{@max_content_type_bytes} bytes, one header value, so no CR, LF,
  NUL or other control character (a tab included), and no leading or
  trailing space. `:ok`, or `{:error, reason}` naming what is wrong (never
  the value: it is the plugin's output).
  """
  @spec check_content_type(term()) :: :ok | {:error, String.t()}
  def check_content_type(value) when is_binary(value) do
    cond do
      value == "" ->
        {:error, "the content type is empty"}

      byte_size(value) > @max_content_type_bytes ->
        {:error, "the content type is #{byte_size(value)} bytes, over #{@max_content_type_bytes}"}

      String.match?(value, ~r/[\x00-\x1F\x7F]/) ->
        {:error, "the content type holds a control character (CR, LF, NUL or another)"}

      String.trim(value, " ") != value ->
        {:error, "the content type starts or ends with a space"}

      true ->
        :ok
    end
  end

  def check_content_type(_value), do: {:error, "the content type is not a string"}

  @doc """
  `load/1`'s default: the result of `init/1` with nothing skipped. The
  injected default calls `init/1` through `apply/3`, so a plugin whose
  `init/1` only ever succeeds (or only ever fails or raises) is not flagged
  by the type checker for a clause that can never match.
  """
  @spec load_via_init({:ok, opts()} | {:error, [String.t()]}) ::
          {:ok, opts(), [String.t()]} | {:error, [String.t()]}
  def load_via_init({:ok, opts}), do: {:ok, opts, []}
  def load_via_init({:error, messages}), do: {:error, messages}

  # The defaults for a plugin that does not define its own: `requirements/1`
  # names the request phase when the plugin has it, `settings_schema/0`
  # describes no settings, `sides/0` allows both sides and On error,
  # `load/1` is `init/1` skipping nothing, `side_effect?/0` is false,
  # `outputs/0` registers none, and the four texts (`user_doc/0`,
  # `guide/0`, `recipes/0`, `migration_guides/0`) are nil.
  defmacro __before_compile__(env) do
    {call_definitions, generated} = call_adapter(env)

    phases = if Module.defines?(env.module, {:request, 3}), do: [:request], else: []

    definitions =
      for {function, definition} <- defaults(phases),
          function not in generated,
          not Module.defines?(env.module, function),
          do: definition

    {:__block__, [], call_definitions ++ definitions}
  end

  # A plugin written as `call/3` (`Plugin.CallAdapter`): what it may not
  # define itself, and the definitions the adapter brings. `leave/3` makes it
  # a holding plugin; `refuses:` gives it `on_refusal`.
  defp call_adapter(env) do
    alias AlterneraProxy.Plugin.CallAdapter

    call? = Module.defines?(env.module, {:call, 3}, :def)
    holds? = Module.defines?(env.module, {:leave, 3}, :def)
    refuses = Module.get_attribute(env.module, :alternera_plugin_refuses)

    meta = %{
      holds?: holds?,
      refuses: refuses,
      previews: previews(Module.get_attribute(env.module, :alternera_plugin_previews), holds?),
      streams?: Module.get_attribute(env.module, :alternera_plugin_streams) == true,
      traits: Module.get_attribute(env.module, :alternera_plugin_traits) || %{}
    }

    cond do
      call? ->
        generated = CallAdapter.generated(meta)

        for function <- generated ++ CallAdapter.refused(),
            Module.defines?(env.module, function) do
          {name, arity} = function

          raise CompileError,
            file: env.file,
            description:
              "#{inspect(env.module)} defines call/3, so it may not define #{name}/#{arity}: " <>
                "the call adapter derives it from the step's signature or wraps its opts"
        end

        directional? = Module.get_attribute(env.module, :alternera_plugin_directional) == true
        {[CallAdapter.definitions(meta, directional?)], generated}

      holds? or refuses != %{} or meta.streams? or meta.traits != %{} or
          Module.defines?(env.module, {:signature, 2}) ->
        raise CompileError,
          file: env.file,
          description:
            "#{inspect(env.module)} defines leave/3 or signature/2, or declares refuses:, " <>
              "streams: or a trait option (#{Enum.map_join(@trait_options, ", ", &"#{elem(&1, 0)}:")}), " <>
              "which are call/3's"

      true ->
        {[], []}
    end
  end

  # A step that holds skips a preview unless it says otherwise; any other
  # runs in one unless it says `previews: :skip`.
  defp previews(nil, true), do: :skip
  defp previews(nil, false), do: :enter
  defp previews(previews, _holds?), do: previews

  defp defaults(phases) do
    text_defaults() ++ behaviour_defaults(phases)
  end

  # The four texts a plugin may carry: nil without a file.
  defp text_defaults do
    for function <- [:user_doc, :guide, :recipes, :migration_guides] do
      {{function, 0},
       quote do
         @impl AlterneraProxy.Plugin
         def unquote(function)(), do: nil
       end}
    end
  end

  defp behaviour_defaults(phases) do
    [
      {{:requirements, 1},
       quote do
         @impl AlterneraProxy.Plugin
         def requirements(_opts), do: unquote(phases)
       end},
      {{:exchange?, 1},
       quote do
         @impl AlterneraProxy.Plugin
         def exchange?(_opts), do: false
       end},
      {{:side_effect?, 0},
       quote do
         @impl AlterneraProxy.Plugin
         def side_effect?, do: false
       end},
      {{:outputs, 0},
       quote do
         @impl AlterneraProxy.Plugin
         def outputs, do: []
       end},
      {{:settings_schema, 0},
       quote do
         @impl AlterneraProxy.Plugin
         def settings_schema, do: []
       end},
      {{:sides, 0},
       quote do
         @impl AlterneraProxy.Plugin
         def sides, do: [:request, :response, :on_error]
       end},
      {{:load, 1},
       quote do
         @impl AlterneraProxy.Plugin
         # Called through `apply/3` so the type checker does not judge the
         # match against what this plugin's `init/1` can return.
         def load(settings),
           do: AlterneraProxy.Plugin.load_via_init(apply(__MODULE__, :init, [settings]))
       end}
    ]
  end
end
