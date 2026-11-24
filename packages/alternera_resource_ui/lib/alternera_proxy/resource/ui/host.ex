defmodule AlterneraProxy.Resource.UI.Host do
  @moduledoc """
  What a resource package's UI needs from the proxy at run time, as a
  behaviour: the page's own way of reading and writing records
  (`AlterneraProxy.Resource.UI.Records` calls it), and messages between a
  package's components.

  A package compiles before the proxy and cannot name its modules. The
  proxy's implementation is `AlterneraProxy.Resources.UIHost`, set with
  `config :alternera_resource_ui, :host, …`; a package's own tests run
  against `AlterneraProxy.Resource.UI.Test.Host`, which calls Ash directly.

  Every callback takes the component's `AlterneraProxy.Resource.UI.Context`
  and a resource module, and reads or writes with the context's tenant and
  actor, so the resource's policies decide. Every `{:error, _}` is logged
  before it is returned.
  """

  alias AlterneraProxy.Resource.UI.Context

  @typedoc "A record, by its id or by its lookup key's value."
  @type ref :: {:id, term()} | {:key, term()}

  @doc """
  A page of records: `{:ok, %{records, count}}`. Options: `:search` (a text
  the simple search looks for in `:search_in`, a list of attribute names,
  by default the resource's list fields), `:filter` (attribute to value),
  `:sort` (`[{attribute, :asc | :desc}]`), `:limit` (at most 200, default
  50) and `:offset`.
  """
  @callback list(Context.t(), module(), keyword()) ::
              {:ok, %{records: list(), count: non_neg_integer()}} | {:error, term()}

  @doc "A record by id or lookup key; `{:error, :not_found}` without one."
  @callback get(Context.t(), module(), ref()) :: {:ok, struct()} | {:error, term()}

  @doc "Creates a record through the resource's primary create action."
  @callback create(Context.t(), module(), map()) :: {:ok, struct()} | {:error, term()}

  @doc "Updates a record through the resource's primary update action."
  @callback update(Context.t(), module(), struct(), map()) :: {:ok, struct()} | {:error, term()}

  @doc "Deletes a record; refused while other records refer to it."
  @callback delete(Context.t(), module(), struct()) :: :ok | {:error, term()}

  @doc "A record's versions, newest first."
  @callback versions(Context.t(), module(), term()) :: {:ok, list()} | {:error, term()}

  @doc "Restores the record a version holds."
  @callback restore(Context.t(), module(), struct()) :: {:ok, struct()} | {:error, term()}

  @doc "An error's messages, `%{field, message}`, `field` nil for a record-wide one."
  @callback field_errors(term()) :: [%{field: String.t() | nil, message: String.t()}]

  @doc """
  Sends `message` to the components subscribed to `topic`, on every node.
  The topic is already scoped to the package and tenant
  (`AlterneraProxy.Resource.UI.broadcast/3`).
  """
  @callback broadcast(topic :: String.t(), message :: term()) :: :ok

  @doc "The configured host module."
  @spec impl() :: module()
  def impl, do: Application.fetch_env!(:alternera_resource_ui, :host)
end
