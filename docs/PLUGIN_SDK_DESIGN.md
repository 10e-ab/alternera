# Breaking the Location cycle

Design note, 2026-10-31, follows `docs/MODULARIZATION_RESEARCH.md`
("Extracting pipeline plugins", step 1). The goal is an SDK under
`AlterneraProxy.Plugin.*` that depends on no `Pipelines` module.

## The cycle

`Plugins.Location` is the shared language of steps: parsing a location,
reading and writing it against the exchange view. Nineteen files outside
`plugins/` call it, including the runner, so it belongs in the SDK. It uses
very little of `Pipelines`:

| Location uses | Which functions | That module depends on |
|---|---|---|
| `Pipelines.Body` | `read/1`, `t/0` | nothing internal |
| `Pipelines.StepOutputs` | `fetch/3`, `scope/0` | `Plugin.JsonPath` |
| `Pipelines.CallInputs` | `name?/1`, `fetch/3` | `Flow`, `Node`, `Location`, `Script.Reads` |
| `Pipelines.ContextDeclarations` | `convert/2`, a delegate to `Declarations` | `CallInputs`, `Declarations` |

The back edges come from the last two. `CallInputs` and `Declarations` use
`Location` to parse and read inputs, and that direction is right: pipelines
depend on the SDK. The two functions `Location` needs from each are small
and pure, so the cycle goes by moving them.

## Steps

Each step is one mechanical commit that keeps the suite green.

1. Move `Pipelines.Body` to `Plugin.Body` and `Pipelines.StepOutputs` to
   `Plugin.StepOutputs`.
2. Add `Plugin.Input` with the name pattern, `name?/1` and `fetch/3`, taken
   from `CallInputs`, which keeps a delegate for its callers.
3. Add `Plugin.ValueType` with `convert/2`, taken from `Declarations`, which
   keeps a delegate as well.
4. Move `Plugins.Location` to `Plugin.Location`.
5. Add a test that fails when a module under `AlterneraProxy.Plugin.*` names
   `AlterneraProxy.Pipelines.*`, so the cycle cannot come back. The package
   took the place of the nested Boundary this step expected: the SDK is an
   application of its own, so the compiler's boundaries do not cover it and the
   test stays the guard.

## Left after this

- `Script.Reads` and `Script.Sandbox` are used by core and the mock scripts.
  They are the next step towards extracting Script.

Done since: `Plugin.Variables` holds the template language, `Plugin.Host` is
the behaviour for tenant variables and allowed methods, and `Location` no
longer matches `%Proxy.Response{}`.

The SDK is now the package `packages/alternera_plugin_sdk`, a path dependency
of the proxy, and the guard covers every application module. `Location` holds
its own copy of the RFC 9110 `token` rule, because a delegate in
`Proxy.Streaming.H1Grammar` would run per byte on the H1 path; a test keeps
the two equal over every byte. The in-memory body limit comes through
`Plugin.Host`, and the host is named under `:alternera_plugin_sdk, :host`.
The module names did not change, so compiled pipelines stored as bytecode
still find them.

Map is the first plugin in a project of its own,
`packages/alternera_plugin_map`, and it needed one thing more from the SDK:
`JsonArrayStream`, which Script shares. It stays in `@experimental`, because
`:plugins` would ship it.

What Map did not settle was the step editor, a LiveComponent built on
`AlterneraProxyWeb` and the pipeline editor. It moved into the package once the
editor contract existed; see "The step editor" below.

## The step editor

A plugin that leaves without its editor is still tied to the proxy, which
keeps depending on it for the editor's sake. So an editor has to be able to
leave with its plugin. `editor/0` can already return a LiveComponent module,
and `step_editor/1` passes it on; what is missing is what such a module builds
on. Today's editors show how little that is.

### What an editor uses today

Measured over the 13 editors under `pipelines_live/plugins/`:

- **The protocol is two functions.** `PipelinesLive.Editor` is named 27 times,
  all of them `notify_step_settings_changed/2` (24) or `request_step_input/3`
  (3, Script only). Both are one `send_update/2` to the `notify` assign, so
  nothing in them needs the editor itself.
- **The props are the rest of the protocol.** `StepBodies` passes every editor
  the same 24 assigns, of which an editor reads what it needs. Map reads
  `settings`, `prefix`, `id` and `read_only`, plus `notify` and `node_key`
  through the notify.
  The list is a contract nobody has written down.
- **Shared parts are the real dependency.** `LocationPicker` (657 lines) is
  named in 8 files and `TargetList` (523) in 5. `Editor.StepFields` is named
  in 10, but they call only two of its functions, `section_toggle` and
  `disclosure`. Map uses none of them; Script uses all three.
- **`use AlterneraProxyWeb, :live_component`** brings `Phoenix.LiveComponent`
  plus every imported component. Map needs `<.icon>` alone, and its other
  styling is plain classes.

### Two costs outside Elixir

- **Tailwind** scans `lib/alternera_proxy_web`, `assets/css` and `assets/js`
  (`assets/css/app.css`). A utility class that appears only in a package is
  not generated, and `<.icon>`'s `hero-*` classes come from the same scan. The
  packages need an `@source`.
- **JS hooks.** Script's editor uses the `LuaEditor` hook from `assets/js`. A
  package has no way to bring a hook today. Map has none, so this waits for
  Script.

### The choice

The three candidates were a package holding the editor protocol and shared
components, a declarative form the proxy draws from a plugin's description, and
both. A declarative form fits neither Map's field rows nor Script's code
editor, so it would not move the plugins this work is for.

The contract is therefore **a package, `packages/alternera_plugin_editor`**,
depending on `phoenix_live_view`. It is apart from the SDK so that the runtime
SDK keeps Jason as its only dependency. It starts as:

1. `AlterneraProxy.Plugin.Editor`, with `notify_step_settings_changed/2`, and a
   documented list of the props. `PipelinesLive.Editor` delegates to it.
2. `<.icon>`, by way of the `hero-*` span it already is.

### Steps

Steps 1 and 2 are done. The figures above are from before them, when
`MapEditor` was one of the 13 editors under `pipelines_live/plugins/`. It is
now `AlterneraProxy.Plugins.Map.Editor`, and `Plugin.Editor.props/0` is the
list of props, which a test keeps equal to what `StepBodies` passes.

1. Create the package with the above. Add the Tailwind `@source`.
2. Move `MapEditor` into `packages/alternera_plugin_map`, the plugin's
   `editor/0` returns the module, and the `:map` clause in `step_editor/1`
   goes. This proves the contract on an editor with no shared parts.
3. Move what Script needs when Script moves: `LocationPicker`, `TargetList`,
   the two `StepFields` components, and a way to bring a JS hook.
   These modules name `Pipelines`, `EditorTree`, `EditingInside` and
   `EditingPresence`, which stay in the proxy, so those references need
   sorting out first; that work is not measured yet.

Core plugins keep their editors in the proxy. Only a plugin that leaves needs
any of this.

## Cost

`Body` and `StepOutputs` are named in 58 files. The parked External plugin
branch touches the same code and needs a rebase after each move, so it is
cheaper to land this series together than one step at a time across weeks.
