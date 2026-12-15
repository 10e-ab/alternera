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

`mix alternera.plugin` adds a package to your checkout's build, from Hex,
from a git repository at a tag, or from a directory:

```bash
mix alternera.plugin add my_plugin
```

```bash
mix alternera.plugin add my_plugin --git https://example.com/my_plugin.git --tag v1.0.0
```

```bash
mix alternera.plugin add my_plugin --path ../my_plugin
```

It writes `config/plugins.exs`, a git-ignored data file, fetches and
compiles the package, finds the modules in it that are plugins (`--only`
names the ones to build in), and regenerates the plugin assets. The file
can be written by hand too:

```elixir
%{
  deps: [{:my_plugin, git: "https://example.com/my_plugin.git", tag: "v1.0.0"}],
  plugins: [MyPlugin],
  resource_domains: []
}
```

`mix alternera.plugin list` shows every package of the build, where it
comes from, its plugin ids and its installation settings; `remove` takes a
package out and names the pipelines that still use its plugins. The
first-party packages that live in repositories of their own are listed in
the tracked `config/plugin_packages.exs`, and are turned off in the UI, not
removed.

With the file present the lock is `plugins.lock`, git-ignored and seeded from
`mix.lock`, so your build changes no tracked file. It is seeded once, and
`plugins.lock.base` (git-ignored too) keeps the `mix.lock` it came from.
When a later `mix.lock` moves a package on that `plugins.lock` still holds
at the old entry, `mix` warns and names the packages; run
`mix alternera.sync_plugins_lock` to copy those entries over and fetch them.
Every other entry stays, so your plugins' own packages keep their versions,
and a package a plugin needs at another release than `mix.lock`'s is not
reported while `mix.lock` leaves it alone. In a Docker build the file, the
lock and its base are copied in, before `mix deps.get`, and only `packages/` comes with
them: a `path:` dependency has to live under `packages/` there, and a private git
dependency needs build secrets. The dev image builds without plugins.

A plugin that needs settings of the installation rather than of a step (a
host to run on, a limit) declares them with `installation_schema/0`; the
operator sets them in the installation settings file
(`ALTERNERA_PLUGINS_CONFIG`, the user guide's Plugins page), checked when
the node starts.

## Examples

[`example_plugin/`](https://github.com/10e-ab/alternera-sdk/tree/main/example_plugin)
in the SDK's repository is the smallest plugin worth copying.
`examples/my_script` here is a complete one: a small language in Gleam, a
thin Elixir module for the contract, a store write and a pipeline call
through `Alternera.Plugin.Provisional`, and an editor.
`docs/design/USER_PLUGINS_DESIGN.md` has the reasons behind the contract.
