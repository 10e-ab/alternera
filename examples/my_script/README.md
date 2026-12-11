# My Script 2.0

A scripting plugin in a project of its own, and the proof that a plugin needs no
change to the proxy. The language is in Gleam (`core/`). The Elixir around it is
what the contract asks for: the names in `lib/my_script/plugin.ex`, and the
LiveComponent in `lib/my_script/editor.ex`.

```
upper
prefix "hello "
count "visits" "total"
```

`vendor/my_script_core` is the Gleam package as compiled Erlang, so building the
proxy needs no Gleam. After a change in `core/`, rewrite it:

```bash
./build_core.sh
```

Its own tests need no proxy:

```bash
mix deps.get && mix test
```

To build it into the proxy, from the proxy's root:

```bash
mix alternera.plugin add my_script --path examples/my_script
```

or copy the file the task would write:

```bash
cp examples/my_script/plugins.exs config/plugins.exs
```

```bash
mix deps.get && mix assets.build
```

`proxy_test/` runs it on real traffic, and CI copies that file into `test/` for
the build with a plugins file. `docs/WRITING_PLUGINS.md` is the guide.
