# Plugins developers can write

Design note, 2026-11-01. Status: decided direction, reviewed against the code at
626d2d5b4, not built. It follows `docs/PLUGIN_SDK_DESIGN.md`.

## The goal

A developer who uses the proxy writes a plugin of their own, in any language
that runs on the BEAM, and it can be as capable as the ones we ship. The test
case is "My Script 2.0": a scripting plugin whose logic is in Gleam, in a project
of its own.

Adding a dependency and rebuilding the proxy is an accepted limit. Changing the
proxy's source is not: nobody forks it to install a plugin.

## Decisions

- **A plugin is a BEAM package** in the proxy's node, trusted like a dependency
  (the behaviour's "Trust" section). Nothing is loaded at run time, and there is
  no manifest format.
- **A plugins file** names the plugins to build with.
- **The editor is a LiveComponent.** There is no JS editor option.
- **The promise stays small.** See "What we promise".
- **Script is the acceptance test.** It moves onto the SDK and stays in this
  repository. Tests keep it there, so the contract cannot drift away from what a
  full plugin needs. The proxy's own Lua use (`Testing.MockScript`,
  `ResponseScript`) may keep calling Script's engine; that is the proxy using a
  plugin, and it sits on the allow-list with that reason.

Livebook's smart cells are the model for the first three: a Hex package, a small
contract that grows only by optional additions, plain data as settings. We do
not copy its separate runtime node: a step runs inside every request.

## The plugins file

`config/plugins.exs`, git-ignored, absent by default, is a Config file:

```elixir
import Config

config :alternera_proxy, :plugins, [MyScript.Plugin, Acme.Lookup.Plugin]

config :alternera_proxy, :plugin_deps, [
  {:my_script, "~> 2.0"},
  {:acme_lookup, path: "../acme_lookup"}
]
```

It has to be a Config file. `config.exs` brings it in with `import_config` when it
exists, and that is what makes Mix notice an edit: a file read with
`Code.eval_file` is not tracked, so `@configured` in `AlterneraProxy.Plugins`
would go stale and the compile_env check would refuse the boot. `mix.exs` reads
the same file with `Config.Reader.read!/1` for its dependencies. From there
`Plugins.check_build!/0`, `check_configured!` and `package_apps/0` already work.

Building without changing a tracked file takes three more changes:

- **The lock.** `mix deps.get` writes plugin dependencies into the tracked
  `mix.lock`. When the file exists, `mix.exs` sets `lockfile: "plugins.lock"`, a
  git-ignored file seeded from `mix.lock`.
- **The assets.** `assets.build` rewrites `assets/js/plugin_hooks.js` and
  `assets/css/plugin_sources.css`, which are tracked. They become git-ignored
  build output, and the test checks `render_js/1` and `render_css/1` on a fixture
  list. A fresh clone then needs `mix setup` before it builds assets; `mix setup`
  and `assets.deploy` already run the task.
- **Docker.** The file has to be copied before `mix deps.get` in the Dockerfile,
  and its absence has to be allowed. A `path:` plugin outside the build context
  cannot work, and a private git dependency needs build secrets. The Observatory
  runner stage builds without plugins.

A plugin also needs the SDK and the editor package from outside this repository,
as a Hex package or a git dependency. The proxy's own path dependencies then need
`override: true` so that Mix does not call the two divergent. One CI job builds
with a fixture plugins file, since no other job has one.

## What we promise

Everything a plugin can reach is not everything we promise. A plugin runs in the
same BEAM, so nothing stops it calling any module; the SDK decides what stays
stable.

- **Stable:** what the behaviour's "Compatibility" section covers, extended to
  name `Plugin.Host`, `Plugin.Targets`, `Plugin.Template`, `Plugin.Body`,
  `Plugin.Variables`, `Plugin.JsonPath` and `Plugin.Editor.props/0`, which it does
  not name today. Each is reviewed before it is named: naming one is the promise.
- **Provisional:** capabilities added for Script. They live under
  `AlterneraProxy.Plugin.Provisional.*`, their documentation says so, and a
  change to them needs a changelog line but no new major. One moves to stable
  only when a plugin outside this repository has used it and it has not changed
  for a release.
- **Everything else:** possible, and unsupported.

Three rules keep the tiers honest:

- An optional callback on the behaviour is stable on arrival, by "Compatibility".
  So a new analysis or editor callback goes on a separate behaviour under
  `Plugin.Provisional`. The runner dispatches with `function_exported?`, so this
  needs no change to the contract.
- A new key on `t:context/0` is stable on arrival too. Provisional context data
  stays undeclared and is read only through `Plugin.Provisional.*` functions.
- The namespace has nothing to do with the context's `:provisional?` key, which
  marks a request phase running on the head only to decide whether the body must
  be read. The module documentation says so.

To keep the promise small, the order of preference for anything Script needs is:
move it into Script, then give it a provisional home, and only then make it
stable.

**Enforcing the major.** `sdk:` defaults to the SDK a plugin compiles with, which
under the plugins file is always the proxy's, so `check_sdk!` can never fire, and
`override: true` turns Mix's version check off as well. So a plugin from outside
this repository has to state `sdk:`, and the check refuses one that does not. The
package version is tied to `@sdk_version`: the package is 0.1.0 while the SDK is
1, so a plugin cannot yet ask for `~> 1.0`.

## What Script still uses

Re-measured 2026-11-01 from the beams at 626d2d5b4, with `script.ex`'s imports
reconciled by hand against its source.

| Script uses | Proposal | Promise |
|---|---|---|
| `JsonPathSeek`, `XmlRecordStream` | Move into Script: only Script and their tests use them | None |
| `HttpUtils.request_fact(s)` | Already delegates to `Plugin.Variables`: call that | None |
| `MediaType.base_type/kind` | Pure: copy into `Plugin` | Provisional at most |
| `Reductions.own/add_elsewhere` | Pure: move into the SDK | Provisional |
| `Runner.Error.to_map/1` | Hand the step a map, or move `to_map` and the struct | Check |
| `Pipelines.Targets` (3 calls) | Move onto `Plugin.Targets` | Stable once named |
| `Settings.get_pool_setting`, `Defaults.pool_defaults` | Through `Plugin.Host` | Provisional |
| `script_cache_max_entries` | A per-tenant Ash attribute, also read at compile time for the default. A provisional read for Script; a plugin from elsewhere has no tenant setting of its own, and this design does not give it one yet | Provisional |
| `AllowedMethods.for_request` | `Plugin.Host.allowed_methods/1` returns the joined header string; Script needs the list. Add a list variant | Provisional |
| `TenantVars.value/4` | A read function in the SDK, with the secret stamping | Provisional |
| `Store.*` (8 functions), `CacheKey.reserved?` | A store capability through `Plugin.Host`, taking `:store_tenant` from the context, with dry-run inside. Five operations are enough: `lookup`, `preview_update` and `valid_name?` drop out | Provisional |
| The pipeline call | See below | Provisional, last |
| Supervisor children `Cache`, `ReaperTable`, `Reaper` | Stay in `application.ex` while Script is here. A plugin elsewhere has an OTP application of its own | None |

The pipeline call is the hardest row. The `{:call_pipeline, …}` message is
internal to Script, and the runner side is already a context function,
`call_pipeline: %{state, run}`, undeclared in `t:context/0`. What a plugin would
have to follow is the protocol around it: `state` carries the runner's whole frame
and comes back as `:calls_state` and `:called_message` in the extras, `run` has to
execute in the step's process so a sandboxed plugin needs a relay, and the reply
shape and budget capping are part of it. That is one module,
`Plugin.Provisional.Calls`, wrapping a context function, a state token and a
run-in-the-step-process rule. `Runner.call/5` hard-codes `plugin: "script"` and
appears to have no caller: confirm and remove.

Also found: `invoke_in_task` forwards no reduction count, so a Script step on a
spooled body loses its own and `add_elsewhere`'s reductions. Fix it or document it
when `Reductions` moves.

### The proxy on Script

This direction is the larger one. A second scripting plugin gets none of what
these sites do for Script, without an error: the runner keeps a step's body only
when a script names it (`runner.ex:598`), so `steps.x.body` reads nil, and there
is no cycle detection, input check, secret-part tracking or store reference.

| Where | What it does |
|---|---|
| `callers`, `flow`, `context_refs`, `store_refs`, `var_refs`, `call_inputs`, `flow_check` | Analysis of a script's source, 10 sites plus `Script.Reads` aliased in 5 modules |
| `runner.ex` 598, 1119, 5759, 7671 | Body retention, heap exemption, the pipeline call |
| `runner.ex:5768` | Calls `Sandbox.max_heap_words/1` for every plugin's body step: the sizing belongs to the runner, not to Script |
| `secret_parts` (2), `export_import/format` (1) | What a step's settings refer to |

**One analysis callback** over stored settings replaces all of these and the
`step_reads/1` of the earlier plan. `Script.Reads.analyse/1` already computes what
it returns: outputs, context names, inputs, stores, pipelines called, literal
names. It sits on a `Plugin.Provisional` behaviour.

`plugin_dispatch_sites_test.exs` cannot hold this today. Its pattern misses
`with "script" <-`, `%{"plugin" => "script"`, `picked == "script"` and
`initial_settings("script"`, and it does not scan `export_import/`, `components/`
or `mcp/`. Both have to widen.

### The web side

| Script uses | Proposal |
|---|---|
| `use AlterneraProxyWeb, :live_component`, `<.copy_button>` | Plugin editors need a way in that names no web module |
| `request_step_input/3` | Into `Plugin.Editor`, beside `notify_step_settings_changed/2` |
| `LocationPicker`, `TargetList`, `SuggestInput` | Into the editor package, needing only `icon`. `SuggestInput`'s hook has to become colocated |
| `section_toggle/1` | Needs the presence-free form `disclosure/1` already has |
| `Starter.default_source/1` | An optional callback for a step's starting settings |
| `Starter.starter/3` | The receiving end of `request_step_input`: a second callback |
| The `LuaEditor` hook and its esbuild profile | A plugin cannot add a profile. Move the code editor into the editor package, or My Script 2.0 gets a textarea or a colocated hook |
| About 10 `"script"` sites under `pipelines_live` and `components` | Each becomes a callback, or stays with a reason in the widened dispatch-sites test |
| `Folds.@configuration_editors` | A callback or a marker on the editor, since a module cannot be in a list of ids |

## Other BEAM languages

**Gleam goes through a thin Elixir module.** The contract's required names include
`__plugin__/0`, `exchange?/1` and `side_effect?/0`, and a Gleam identifier can have
neither a `?` nor a leading underscore: Gleam 1.19 refuses both. Gleam also has no
behaviour declaration. So a Gleam plugin is an Elixir module with
`use AlterneraProxy.Plugin` that calls Gleam, beside the thin LiveComponent. The
proof's bar is that the logic is in Gleam, which meets the goal.

**Erlang and LFE can go without the macro**, with work. `__before_compile__`
supplies eight required callbacks: `user_doc`, `requirements`, `exchange?`,
`side_effect?`, `outputs`, `settings_schema`, `sides` and `load`. A module without
them boots today, because `check_plugin!` tests only `__plugin__/0`, and crashes on
first use. A module with all twelve required functions and one phase passes
`Plugin.Test.Contract`, tried against the SDK source. So the twelve get documented
and `check_plugin!` refuses a module missing any.

**The Gleam build.** `gleam export hex-tarball` holds the compiled `.erl` files, so
a plugin's Gleam package builds with `manager: :rebar3` and the proxy's build needs
no Gleam compiler. `gleam_stdlib` comes from Hex the same way. `mix_gleam` is not
needed.

**Tried on 2026-11-01**, on an unmerged branch, with a separate project built
through `config/plugins.exs` and no `gleam` on the path. It passed
`Plugin.Test.Contract`, `Plugins.check_build!/0` held, a real response through
`H1PoolForwarder` came back rewritten by Gleam, and the step was recorded with its
summary. Its LiveComponent mounted in the pipeline editor and took input.
`plugins.lock` left `mix.lock` untouched, and `mix alternera.plugin_assets`
rewrote both tracked asset files, as "The plugins file" expects. The plugin's
logic was a few lines of Gleam, so this proves the route, not a scripting plugin.

## Order of work

1. The guards (#561). Two allow-lists that may only shrink: Script's calls past the SDK,
   built on `forbidden_calls/2`, and the proxy's references into Script, by module.
   Plus the widened dispatch-sites test. Nothing else changes. The first list has
   to run against a fresh build, and neither sees a compile-time call, so
   `cache.ex:49` is listed by hand.
2. A trivial Gleam plugin through a hand-written plugins file, on a branch, not to
   merge. Done: see "Other BEAM languages".
3. Move what is Script's own into Script, and the one-line fixes.
4. A `Plugin.Host` stand-in in `Plugin.Test`, since `Host.impl/0` raises in a
   plugin's own project the moment a capability is called. Then the provisional
   capabilities, one PR each, smallest first, the pipeline call last.
5. The analysis callback, and the runner's heap sizing out of Script.
6. The web side, starting with moving the pickers into the editor package.
7. The plugins file, the required `sdk:`, and the SDK reachable from outside.
8. My Script 2.0: a real plugin in a project of its own, built through the plugins
   file. That is the proof.

Steps 1 and 3 to 6 can stop at any point and leave the proxy better than they
found it, which makes this a safe thing to try. The length of the two allow-lists
is the measure of how far it got.

## Not checked

- A release or Docker build with a plugins file, and that editing the file
  recompiles. Those claims above come from Mix's source and rules.
- A Gleam package published to Hex: the trial used an unpacked tarball by path.
- The pipeline call paths were read, not run.
- That `Runner.call/5` has no caller outside what was searched.

Resolved by the review: `MediaType` and the request facts are pure; a store call
through `Plugin.Host` costs about 235 ns, negligible beside its ETS read; Sobelow
and Boundary are low risk, since CI has no plugins file and Boundary checks this
application only.
