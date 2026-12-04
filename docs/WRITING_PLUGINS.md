# Writing a plugin

A plugin is a step in a pipeline. It is an Elixir module in a Mix project of its
own, in any BEAM language behind a thin Elixir module, and it is built into your
proxy. There is no loading at run time: add it to the plugins file and rebuild.

Reference data (currencies, units of measure, VAT codes) that tenants keep
records of is a resource package instead: see
[Writing a resource package](WRITING_RESOURCE_PLUGINS.md).

## The project

The SDK is its own project, [alternera-sdk](https://github.com/10e-ab/alternera-sdk),
under the Apache License 2.0, so a plugin is yours to license as you choose.

```elixir
# mix.exs
defp deps do
  [
    {:alternera_plugin_sdk, "~> 0.9.0"},
    # Only with an editor of your own:
    {:alternera_plugin_editor, "~> 0.9.0"}
  ]
end
```

The packages go to Hex with the 0.9.0 release. Until then, name them in
that repository at its release tag (the repository is private until the
release, so this needs read access to it):

```elixir
{:alternera_plugin_sdk,
 git: "https://github.com/10e-ab/alternera-sdk.git",
 tag: "v0.9.0",
 subdir: "alternera_plugin_sdk"}
```

Inside a proxy build these resolve to the proxy's own copies.
`example_plugin/` in the SDK's repository is a small plugin to copy, with
its tests.

```elixir
defmodule MyPlugin do
  use Alternera.Plugin,
    sdk: 1,
    id: "my_plugin",
    name: "My plugin",
    description: "Copies one place of the exchange to another."

  alias Alternera.Plugin.{Inputs, Location}

  @impl true
  def settings_schema,
    do: [
      Map.put(Location.schema_field("from", "The place to read."), :role, :location),
      Map.put(Location.schema_field("to", "The place to write."), :role, :target)
    ]

  @impl true
  def init(%{"from" => from, "to" => to}) do
    case {Location.parse(from), Location.parse(to)} do
      {{:ok, from}, {:ok, to}} -> {:ok, %{from: from, to: to}}
      {from, to} -> {:error, for({:error, message} <- [from, to], do: message)}
    end
  end

  def init(_settings), do: {:error, ["from and to are required"]}

  @impl true
  def call(inputs, opts, _context) do
    case Inputs.read(inputs, opts.from) do
      {:ok, value} -> {:ok, [{opts.to, value}]}
      :missing -> {:skip, "nothing to copy"}
      {:error, message} -> {:error, "unreadable_value", message}
    end
  end

  @impl true
  def editor, do: MyPlugin.Editor

  @impl true
  def describe(_settings), do: "my plugin"
end
```

`sdk:` is required. It is the major version of the contract the plugin was
written against, and the proxy refuses to boot on another one.
`Alternera.Plugin` documents the callbacks, and
`Alternera.Plugin.Editor` the step editor. An editor is a LiveComponent.

## Inputs in, writes out

A step is `call/3`: it reads through the inputs and returns what to write, and
the proxy writes it. Give the settings fields a `role` in `settings_schema/0`
(`:location` for a place the step reads, `:target` for one it writes,
`:template` for text with `${…}`). The step's phase, and what the editor and the
save's checks ask about it, follow from the roles; `signature/2` adds what
they cannot say. A step whose settings touch nothing (a fixed answer) runs in
its side's head phase.

What the roles cannot say about how the step runs, you state as `use` options,
each `true` or `false` (the default):

```elixir
use Alternera.Plugin, ..., any_phase: true, stoppable: true
```

- `any_phase:` the step runs wherever the pipeline reaches it, a body phase
  with no body included (a step that answers or fails).
- `body_required:` the step runs, to fail, on a body the proxy could not hold;
  its context's `unheld` says why.
- `stoppable:` the step keeps to its time itself, so the proxy's watchdog does
  not stop it.
- `run_in_task:` the step runs in a task the proxy can kill.
- `body_handles:` a body held in a file reaches the step as a handle, not
  read into memory.
- `exchange:` the step reads the exchange as a whole, beyond the places its
  settings name.
- `writes_url:` the step may write the request's URL.
- `tenant_vars:` the step gets the tenant's variables even when no template of
  its settings references one, for text it resolves at run time.
- `checks_head:` a step that reads its side's body runs on the head too, at
  its place among the head steps, for what it can check without the body.
  `context.phase` says which run it is; a `carry` its head run returns in
  `extra` reaches its body run as `context.carried`. A configurable enum may
  then list `skips_head` and `skips_body`: values a Configuration step sets
  to leave one run out.

`call/3` answers `{:ok, writes}` (or with a summary for the execution row),
`{:ok, inputs}` (or with a summary) after writing into its inputs with
`Inputs.with_write/3`, which spares the proxy writing them a second time,
`{:respond, answer, writes}` to answer the exchange, `{:refuse, type,
message, retry_in_ms}` with a type `refuses: %{type => status}` declares,
`{:skip, reason}`, `{:return, value}`, or a failure: `{:error, type,
message}`, or `{:error, type, message, %{status: status, outputs: values}}`
(either key optional) for the status of the error answer and the step's
outputs as it failed. A plugin with `refuses:` gets an `on_refusal` setting
on each step: fail, or answer with the refusal and skip to After. Anything
else fails the step `invalid_result`, and the proxy logs it.

Every write `call/3` returns is checked in production too: its kind (a
variable, a request header, the response status …) must be one the
signature writes, or the step fails `invalid_result`. The recording masks
secrets in the parts a step declares it writes, so a write outside them
would escape it.

A step with outputs (`outputs/0`: what later steps read as
`${steps.<id>.<name>}`) returns them as `{:ok, writes, summary, %{outputs:
values}}`, every name one `outputs/0` registers. It never writes its own To
rows: put the list in the schema with `Targets.schema_field/2`, and the
proxy writes each row from the outputs, and from a failure's `outputs` picks
what the rows name. `Alternera.Plugins.Validate` is written this way.

A template is resolved by where it sits in the settings, not by its text:
`Inputs.resolve(inputs, ["values", 0, "value"])`. A field with `secrecy:
:plain` (text a client sees, such as an answer's body) refuses a
`{{secret.…}}` reference there.

When the schema cannot name what the step writes, because the place is
known only at run time (a header a tenant's profile names, a variable a
script picks), define `signature(settings, derived)` and add to the
derived signature, for example `Signature.part_entry(:request_headers)`
for any request header. It may only add; the phase follows from the
result.

In tests (`config :alternera_plugin_sdk, :strict_inputs, true`) a read or
a write at a place the signature does not declare raises, so a schema that
under-declares shows up in your own suite. `Alternera.Plugins.Set` is
written this way.

## Holding the rest of the exchange

A step that stands in Before and wraps what follows (a gate, a cache) also
defines `leave/3`. Its `call/3` answers `{:hold, state}` to let the rest run
inside it, and `leave/3` gets `state` back exactly once with how the exchange
ended, at the step's Close in After. `{:respond, answer, []}` answers the
exchange itself, and After runs from below the Close. The SDK leaves such a step
out of a dry run and a pipeline test (`previews: :enter` runs it there too) and
answers `sides/0`.

```elixir
  use Alternera.Plugin, ..., refuses: %{"throttled" => 429}

  @impl true
  def call(_inputs, opts, context), do: {:hold, take(opts, context.time_left_ms)}

  @impl true
  def leave(taken, _outcome, _context), do: give_back(taken)
```

`leave/3` reads the exchange as it stands at the Close through
`context.inputs`, as `call/3` reads its inputs. It may also answer
`{:observe_body, {module, state}, summary}` to see the response body as it
goes to the client: `module` implements `Alternera.Plugin.BodyObserver`
(`open/2` with the head that goes out, if it wants it, then `chunk/2`, and
once either `finish/2` or `abort/2`, the abort also when the exchange ended
before any body went out). The Throttle and Circuit breaker packages are written this way;
the proxy's Throttle and Circuit breaker containers call the same plugins
around each outbound call inside them.

`Alternera.Plugin.Test.step!/2` and `run_step/4` run a step as the proxy
does, and `release/3` gives back what it held.

Three optional files go beside the module, each a path relative to the
plugin's file, read at compile time and embedded in it:

```elixir
  use Alternera.Plugin,
    ...,
    docs: "docs/my_plugin.md",
    guide: "docs/guide.md",
    recipes: "docs/recipes.md"
```

- `docs:` is the plugin's page of the user guide (`section: Pipeline
  plugins`, served as `plugin-<id>`; `docs/user/README.md` has the rules).
- `guide:` is what a model reads about the plugin's steps: the proxy's
  `get_pipeline_guide` serves it under the plugin's id after the
  catalogue's entry (sides, settings keys). A few lines on what the
  settings mean and how the step is paired or placed; the Validate and
  Throttle packages under the proxy's `packages/` have one each.
- `recipes:` is whole pipelines with their tests, in the format of
  `lib/alternera/mcp/docs/pipeline_recipes.md`: a `#####` heading,
  a one-line description with `category:` and `labels:` lines, a pipeline
  in a `yaml` block and its tests in another. The proxy indexes them as
  `recipe:<plugin id>/<slug>`, finds them by a query beside its own, and
  runs each through its save check in CI; the Assistant tab's Recipes
  sub-tab lists them with the plugin's id. `Alternera.Plugin.Recipes`
  reads the file, and a file it cannot index fails the build naming the
  recipe. The SDK's contract test checks both files.

## Streaming a body

A plugin that can work on a body as it passes is declared with
`use Alternera.Plugin, streams: true`, and its `call/3` answers
`{:stream, first, {MyFilter, state}, writes}`. `MyFilter` implements
`Alternera.Plugin.BodyFilter`: `chunk/2` for each piece, `finish/1` with
`{:ok, last, summary}`, or `{:skip, last, reason}` when the step took no part,
and an optional `abort/2` that frees what the filter holds when the stream ends
early. `first` goes out before the body, and `writes` may set only the
message's `Content-Type`, since the head is sent before the body. The proxy
feeds the same filter a held body too, so the step has one code path.

The step reads and writes its own body, and says so in `signature/2`:

```elixir
@impl true
def signature(_settings, derived) do
  side = Location.phase_side(derived.direction || :request)
  own = %{location: %{in: Location.own_body(side), path: nil}, at: []}
  %{derived | reads: derived.reads ++ [own], writes: derived.writes ++ [own]}
end
```

A filter that skips must have passed its input on unchanged; the contract test
checks this over a set of bodies, plus any given as `stream_bodies:`. An
optional `stream_hold(opts)` names a reason the step must hold the body with
those settings.

## Processes of its own

A plugin that needs processes (a pool, a cache owner, OS processes behind
ports) starts them from its own OTP application: `mod:` in its `mix.exs`, a
supervisor of its own. A dependency's application starts before the proxy's,
so its processes are up before any pipeline runs a step. The proxy has no
callback for a plugin's children and needs none.

A plugin whose processes serve its steps over HTTP on this node claims a host
suffix under `.internal` (`Alternera.Plugin.Provisional.Upstream`): the
SSRF guard then refuses those names to everyone, and the plugin's own calls
(`Alternera.Plugin.Provisional.Outbound` with `upstream:`) reach its
processes where it says, recorded as exchanges of their own.

## Testing it

The SDK runs with no proxy around. `Alternera.Plugin.Test` holds a context
and a way to run a step, `Alternera.Plugin.Test.Contract` checks the
contract, and `Alternera.Plugin.Test.Host` answers what would ask the proxy,
with no setup. An outbound call goes to the function
`Alternera.Plugin.Test.stub_outbound/1` set; nothing leaves the test.

```elixir
defmodule MyPluginTest do
  use ExUnit.Case, async: true
  use Alternera.Plugin.Test.Contract

  plugin_contract MyPlugin,
    settings: [
      %{
        "from" => %{"in" => "request_headers", "name" => "X-User"},
        "to" => %{"in" => "vars", "name" => "user"}
      }
    ]
end
```

## Building it into the proxy

Create `config/plugins.exs` in your checkout of the proxy. It is git-ignored.

```elixir
import Config

config :alternera, :plugins, [MyPlugin]

config :alternera, :plugin_deps, [
  {:my_plugin, git: "https://example.com/my_plugin.git", tag: "v1.0.0"}
]
```

```bash
mix deps.get
```

```bash
mix assets.build
```

With the file present the lock is `plugins.lock`, git-ignored and seeded from
`mix.lock`, so your build changes no tracked file. In a Docker build the file and
the lock are copied in, before `mix deps.get`, and only `packages/` comes with
them: a `path:` dependency has to live under `packages/` there, and a private git
dependency needs build secrets. The dev image builds without plugins.

## Examples

`example_plugin/` in the SDK's repository is the smallest plugin worth
copying: a step that changes its side's body, a step editor, and tests on the
SDK's kit. `examples/my_script` in the proxy's repository is a complete one: a small language in Gleam, a thin
Elixir module for the contract, a store write and a pipeline call through
`Alternera.Plugin.Provisional`, and an editor. Another BEAM language goes
the same way. A Gleam package exports its compiled Erlang with `gleam export
hex-tarball`, so building the proxy needs no Gleam compiler.

## What is promised

- **Stable:** the `Alternera.Plugin` behaviour and `t:Alternera.Plugin.context/0`:
  `call/3` and its results, `signature/2`, the `use` options, the schema's roles and
  `Alternera.Plugin.Inputs`, and `leave/3` for a step that holds. Its
  "Compatibility" section says what may change.
- **Provisional:** everything under `Alternera.Plugin.Provisional`, such as
  the tenant's stores (`Store`), pipeline calls (`Calls`), a cache for what a
  plugin compiled (`Cache`), HTTP calls out of the proxy (`Outbound`), host
  names a plugin claims (`Upstream`), named inputs (`Inputs`), what a played
  step saves (`SavedOutput`), a step's settings checked against the flow on
  a save (`Checks`) and a step the proxy's response cache looks up
  (`ResponseCache`). It works and Script and Validate are built on it, but
  a release can change it with a changelog line.
- **Everything else:** possible, and unsupported.

`docs/USER_PLUGINS_DESIGN.md` has the reasons.
