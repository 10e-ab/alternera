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

## Testing it

The SDK runs with no proxy around. `AlterneraProxy.Plugin.Test` holds a context
and a way to run one phase, `AlterneraProxy.Plugin.Test.Contract` checks the
contract, and `AlterneraProxy.Plugin.Test.Host` answers what would ask the proxy,
with no setup.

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
  the tenant's stores (`Store`), pipeline calls (`Calls`) and a cache for what a
  plugin compiled (`Cache`). It works and Script and Validate are built on it, but
  a release can change it with a changelog line.
- **Everything else:** possible, and unsupported.

`docs/USER_PLUGINS_DESIGN.md` has the reasons.
