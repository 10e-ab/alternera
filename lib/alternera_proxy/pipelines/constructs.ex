defmodule AlterneraProxy.Pipelines.Constructs do
  @moduledoc """
  The pipeline constructs (`Pipelines.Construct`): the nodes of the
  pipeline language that are stored as steps but run in the runner, not
  as plugins. Their ids are reserved: no plugin may take one
  (`PluginRegistry.check_configured!/0`).

  Each has a kind, the atom a prepared step carries as `construct:`
  (`Runner.Prepare`) and the runner dispatches on (`call_step/3`). A
  lookup, a plugin's id included, matches a function clause and builds
  no metadata.
  """

  alias AlterneraProxy.Pipelines.Constructs

  # A module named in the module body is a compile-time dependency, and
  # the constructs call back into the runner, so the table is written out
  # as function clauses, whose module names are runtime references
  # (`mix xref graph --label compile-connected`). `ConstructsTest` checks
  # it against each construct's `__construct__/0`.

  @doc "Every construct."
  @spec all() :: [module()]
  def all,
    do: [
      Constructs.Call,
      Constructs.ForEach,
      Constructs.Async,
      Constructs.Close,
      Constructs.Continue,
      Constructs.Upstream
    ]

  @doc "Every construct's id."
  @spec ids() :: [String.t()]
  def ids, do: ["call", "for_each", "async", "close", "continue", "upstream"]

  @doc "The construct with this id, or `:error`."
  @spec fetch(term()) :: {:ok, module()} | :error
  def fetch("call"), do: {:ok, Constructs.Call}
  def fetch("for_each"), do: {:ok, Constructs.ForEach}
  def fetch("async"), do: {:ok, Constructs.Async}
  def fetch("close"), do: {:ok, Constructs.Close}
  def fetch("continue"), do: {:ok, Constructs.Continue}
  def fetch("upstream"), do: {:ok, Constructs.Upstream}
  def fetch(_id), do: :error

  @doc "Whether `id` (a plugin id as stored, a string or an atom) names a construct."
  @spec id?(term()) :: boolean()
  def id?(id) when is_binary(id), do: kind(id) != nil
  def id?(id) when is_atom(id) and not is_nil(id), do: id?(Atom.to_string(id))
  def id?(_id), do: false

  @doc "Whether `module` is a construct."
  @spec module?(term()) :: boolean()
  def module?(module), do: kind_of(module) != nil

  @doc "The kind of the construct with this id (`:call`, `:for_each`, …), or nil."
  @spec kind(term()) :: atom() | nil
  def kind("call"), do: :call
  def kind("for_each"), do: :for_each
  def kind("async"), do: :async
  def kind("close"), do: :close
  def kind("continue"), do: :continue
  def kind("upstream"), do: :upstream
  def kind(_id), do: nil

  @doc "The kind of a construct module, or nil for any other module."
  @spec kind_of(term()) :: atom() | nil
  def kind_of(Constructs.Call), do: :call
  def kind_of(Constructs.ForEach), do: :for_each
  def kind_of(Constructs.Async), do: :async
  def kind_of(Constructs.Close), do: :close
  def kind_of(Constructs.Continue), do: :continue
  def kind_of(Constructs.Upstream), do: :upstream
  def kind_of(_module), do: nil
end
