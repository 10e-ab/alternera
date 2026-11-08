# Writing a plugin

A plugin is a step in a pipeline. It is an Elixir module in a Mix project of its
own, in any BEAM language behind a thin Elixir module, and it is built into your
proxy. There is no loading at run time: add it to the plugins file and rebuild.

## The project

```elixir
# mix.exs
defp deps do
  [
    {:alternera_plugin_sdk,
     git: "https://github.com/10e-ab/alternera_proxy.git",
     subdir: "packages/alternera_plugin_sdk",
     tag: "<the proxy version you build with>"},
    # Only with an editor of your own:
    {:alternera_plugin_editor,
     git: "https://github.com/10e-ab/alternera_proxy.git",
     subdir: "packages/alternera_plugin_editor",
     tag: "<the proxy version you build with>"}
  ]
end
```

Inside a proxy build these resolve to the proxy's own copies.

```elixir
defmodule MyPlugin do
  use AlterneraProxy.Plugin,
    sdk: 1,
    id: "my_plugin",
    name: "My plugin",
    description: "What the step does, for the Add step picker.",
    directional: true

  @impl true
  def init(settings), do: {:ok, settings}

  @impl true
  def requirements(_opts), do: [:response_body]

  @impl true
  def response_body(body, _opts, _context), do: {:ok, body, %{}}

  @impl true
  def editor, do: MyPlugin.Editor

  @impl true
  def describe(_settings), do: "my plugin"
end
```

`sdk:` is required. It is the major version of the contract the plugin was
written against, and the proxy refuses to boot on another one.
`AlterneraProxy.Plugin` documents the callbacks, and
`AlterneraProxy.Plugin.Editor` the step editor. An editor is a LiveComponent.

Three optional files go beside the module, each a path relative to the
plugin's file, read at compile time and embedded in it:

```elixir
  use AlterneraProxy.Plugin,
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
  Throttle packages under `packages/` have one each.
- `recipes:` is whole pipelines with their tests, in the format of
  `lib/alternera_proxy/mcp/docs/pipeline_recipes.md`: a `#####` heading,
  a one-line description with `category:` and `labels:` lines, a pipeline
  in a `yaml` block and its tests in another. The proxy indexes them as
  `recipe:<plugin id>/<slug>`, finds them by a query beside its own, and
  runs each through its save check in CI; the Assistant tab's Recipes
  sub-tab lists them with the plugin's id. `AlterneraProxy.Plugin.Recipes`
  reads the file, and a file it cannot index fails the build naming the
  recipe. The SDK's contract test checks both files.

## Processes of its own

A plugin that needs processes (a pool, a cache owner, OS processes behind
ports) starts them from its own OTP application: `mod:` in its `mix.exs`, a
supervisor of its own. A dependency's application starts before the proxy's,
so its processes are up before any pipeline runs a step. The proxy has no
callback for a plugin's children and needs none.

A plugin whose processes serve its steps over HTTP on this node claims a host
suffix under `.internal` (`AlterneraProxy.Plugin.Provisional.Upstream`): the
SSRF guard then refuses those names to everyone, and the plugin's own calls
(`AlterneraProxy.Plugin.Provisional.Outbound` with `upstream:`) reach its
processes where it says, recorded as exchanges of their own.

## Testing it

The SDK runs with no proxy around. `AlterneraProxy.Plugin.Test` holds a context
and a way to run one phase, `AlterneraProxy.Plugin.Test.Contract` checks the
contract, and `AlterneraProxy.Plugin.Test.Host` answers what would ask the proxy,
with no setup. An outbound call goes to the function
`AlterneraProxy.Plugin.Test.stub_outbound/1` set; nothing leaves the test.

```elixir
defmodule MyPluginTest do
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  plugin_contract MyPlugin, settings: [%{"direction" => "response"}]
end
```

## Building it into the proxy

Create `config/plugins.exs` in your checkout of the proxy. It is git-ignored.

```elixir
import Config

config :alternera_proxy, :plugins, [MyPlugin]

config :alternera_proxy, :plugin_deps, [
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

## An example

`examples/my_script` is a complete plugin: a small language in Gleam, a thin
Elixir module for the contract, a store write and a pipeline call through
`AlterneraProxy.Plugin.Provisional`, and an editor. Another BEAM language goes
the same way. A Gleam package exports its compiled Erlang with `gleam export
hex-tarball`, so building the proxy needs no Gleam compiler.

## What is promised

- **Stable:** the `AlterneraProxy.Plugin` behaviour and `t:AlterneraProxy.Plugin.context/0`.
- **Provisional:** everything under `AlterneraProxy.Plugin.Provisional`, such as
  the tenant's stores (`Store`), pipeline calls (`Calls`), a cache for what a
  plugin compiled (`Cache`), HTTP calls out of the proxy (`Outbound`), host
  names a plugin claims (`Upstream`), named inputs (`Inputs`), what a played
  step saves (`SavedOutput`), a step's settings checked against the flow on
  a save (`Checks`) and a step the proxy's response cache looks up
  (`ResponseCache`). It works and Script and Validate are built on it, but
  a release can change it with a changelog line.
- **Everything else:** possible, and unsupported.

`docs/USER_PLUGINS_DESIGN.md` has the reasons.
