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
  `old`, a name of `kind` (`:step`, `:step_output`, `:var`, `:context`,
  `:input`, `:inner` or `:store`): the references `step_reads/1` and
  `stores/1` report, which the proxy cannot rewrite itself because it does
  not know the plugin's language. `:unknown` when the plugin cannot say that
  the rewrite moves exactly those references and nothing else; the proxy then
  leaves the settings as they are. The proxy rewrites the settings' locations,
  conditions and templates itself: a plugin rewrites only what it alone reads.
  """
  @callback rename(settings :: map(), kind :: atom(), old :: String.t(), new :: String.t()) ::
              {:ok, map()} | :unknown

  @optional_callbacks step_reads: 1,
                      pipelines_called: 1,
                      stores: 1,
                      secret_references?: 1,
                      own_heap?: 0,
                      rename: 4
end
