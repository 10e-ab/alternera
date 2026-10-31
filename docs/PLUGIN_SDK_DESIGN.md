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

What Map did not settle is the step editor. `MapEditor` is a LiveComponent
built on `AlterneraProxyWeb` and the pipeline editor, so it stays in the proxy
and `editor/0` names it by id. A plugin that leaves with its editor needs the
SDK to offer an editor contract, and that contract does not exist yet.

## Cost

`Body` and `StepOutputs` are named in 58 files. The parked External plugin
branch touches the same code and needs a rebase after each move, so it is
cheaper to land this series together than one step at a time across weeks.
