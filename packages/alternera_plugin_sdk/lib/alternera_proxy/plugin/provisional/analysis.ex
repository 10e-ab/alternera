defmodule AlterneraProxy.Plugin.Provisional.Analysis do
  @moduledoc """
  Provisional: added for Script, and a change to it needs a changelog line but
  no new major (`docs/USER_PLUGINS_DESIGN.md`). The namespace has nothing to do
  with the context's `:provisional?` key.

  What a plugin whose settings hold a program tells the proxy about it, from the
  stored settings and without running it. Every callback is optional. A plugin
  that exports none is read by its settings alone.
  """

  @typedoc """
  What a step reads: `:fields` lists `"req.body"`, `"res.headers"`, `"vars"`,
  `"steps.<id>.<output>"`, `"input.<name>"`, `"context.<name>"` and `"context"`
  for the whole table. `:unknown` says it may read anything of the exchange, and
  `:steps_unknown` any step's output.
  """
  @type reads :: %{
          required(:fields) => [String.t()],
          required(:unknown) => boolean(),
          optional(:steps_unknown) => true
        }

  @doc "What a step with these settings reads, or nil when it holds nothing to analyse."
  @callback step_reads(settings :: map()) :: reads() | nil

  @doc """
  The pipelines the step calls by a name its settings show, for cycle checks and
  callers. A list, even empty, says the step can call pipelines with inputs the
  proxy cannot read.
  """
  @callback pipelines_called(settings :: map()) :: [String.t()]

  @doc "The named stores the step reads and writes: `{reads, writes}`."
  @callback stores(settings :: map()) :: {[String.t()], [String.t()]}

  @doc "Whether the step may write a tenant secret into what it writes."
  @callback secret_references?(settings :: map()) :: boolean()

  @doc "Whether the plugin limits its own heap, so the runner does not limit the step's."
  @callback own_heap?() :: boolean()

  @doc """
  `settings` with the plugin's own text pointing at `new` wherever it names
  `old`, a name of `kind` (`:step`, `:var`, `:context`, `:input`, `:inner`
  or `:store`; for a key of a keyed step output, `{:step_output, step_id,
  output}` where another step reads it and `{:own_output, output}` in the
  step that gives it, its own text and its declaration): the references
  `step_reads/1` and `stores/1` report, which the proxy cannot rewrite
  itself because it does not know the plugin's language. `:unknown` when the plugin cannot say that
  the rewrite moves exactly those references and nothing else; the proxy then
  leaves the settings as they are. The proxy rewrites the settings' locations,
  conditions and templates itself: a plugin rewrites only what it alone reads.
  """
  @callback rename(
              settings :: map(),
              kind :: atom() | tuple(),
              old :: String.t(),
              new :: String.t()
            ) ::
              {:ok, map()} | :unknown

  @doc """
  The keys of keyed outputs a change of a step's settings from `before` to
  `later` renames, as `{output, old_key, new_key}`: what the plugin's own
  declaration of its keys says was renamed, never a guess from its text.
  The proxy then takes what reads the old key along. `[]` for none.
  """
  @callback output_renames(before :: map(), later :: map()) ::
              [{String.t(), String.t(), String.t()}]

  @doc """
  What the plugin finds questionable in a step with `settings`, each a
  sentence without the step's name (the proxy prefixes it): a save with
  warnings goes through, and the warnings are reported with it. `[]` for
  none.
  """
  @callback warnings(settings :: map()) :: [String.t()]

  @optional_callbacks step_reads: 1,
                      pipelines_called: 1,
                      stores: 1,
                      secret_references?: 1,
                      own_heap?: 0,
                      rename: 4,
                      output_renames: 2,
                      warnings: 1
end
