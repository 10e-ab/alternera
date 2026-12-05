# Writing a plugin

A plugin is a step in a pipeline: an Elixir module in a Mix project of its
own, built on the SDK and built into the proxy. The guide to writing one is
in the SDK's repository, beside the contract it describes:
[Writing a plugin](https://github.com/10e-ab/alternera-sdk/blob/main/docs/writing-plugins.md).
Reference data is a resource package instead:
[Writing a resource package](WRITING_RESOURCE_PLUGINS.md).

This page keeps what is about this repository: building a plugin in, and the
example that lives here.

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

[`example_plugin/`](https://github.com/10e-ab/alternera-sdk/tree/main/example_plugin)
in the SDK's repository is the smallest plugin worth copying.
`examples/my_script` here is a complete one: a small language in Gleam, a
thin Elixir module for the contract, a store write and a pipeline call
through `Alternera.Plugin.Provisional`, and an editor.
`docs/design/USER_PLUGINS_DESIGN.md` has the reasons behind the contract.
