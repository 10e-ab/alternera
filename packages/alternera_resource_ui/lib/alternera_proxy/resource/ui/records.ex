defmodule AlterneraProxy.Resource.UI.Records do
  @moduledoc """
  The records a component shows, read and written the way the Resources
  page does: through the host (`AlterneraProxy.Resource.UI.Host`), with the
  context's tenant and actor, so the resource's policies decide, the
  history records the change, a cached resource drops its key, and every
  error is logged.

  `resource` defaults to the context's own resource. Calling Ash directly
  on the package's resources with `AlterneraProxy.Resource.UI.opts/1` is
  just as allowed, and reaches what these do not (a custom action, a
  calculation, an aggregate); log every `{:error, _}` there yourself.
  """

  alias AlterneraProxy.Resource.UI.Context
  alias AlterneraProxy.Resource.UI.Host

  @doc """
  A page of records of `resource` (the context's own when left out); see
  `c:AlterneraProxy.Resource.UI.Host.list/3` for the options.

      Records.list(ctx, limit: 10)
      Records.list(ctx, MyPackage.Currency, search: "kr")
  """
  @spec list(Context.t(), module() | keyword(), keyword()) ::
          {:ok, %{records: list(), count: non_neg_integer()}} | {:error, term()}
  def list(ctx, resource_or_opts \\ [], opts \\ [])

  def list(ctx, opts, []) when is_list(opts), do: Host.impl().list(ctx, module(ctx, nil), opts)

  def list(ctx, resource, opts) when is_atom(resource),
    do: Host.impl().list(ctx, module(ctx, resource), opts)

  @all_max 1000
  @all_page 200

  @doc """
  Every record of `resource` that `opts` select (`list/3`'s options but
  `limit` and `offset`), read a page at a time, up to `max:` records
  (#{@all_max} by default): `{:ok, %{records, count, truncated?}}`, where
  `truncated?` says there are more than `max` and `count` how many. Show
  the reader when it is true rather than leave the rest out unsaid.

      {:ok, %{records: units, truncated?: more?}} = Records.all(ctx, MyPackage.Unit)
  """
  @spec all(Context.t(), module() | nil, keyword()) ::
          {:ok, %{records: list(), count: non_neg_integer(), truncated?: boolean()}}
          | {:error, term()}
  def all(ctx, resource \\ nil, opts \\ []) do
    {max, opts} = Keyword.pop(opts, :max, @all_max)
    opts = Keyword.drop(opts, [:limit, :offset])
    module = module(ctx, resource)
    all_pages(ctx, module, opts, max, 0, [])
  end

  defp all_pages(ctx, module, opts, max, offset, acc) do
    limit = min(@all_page, max - offset)

    case Host.impl().list(ctx, module, opts ++ [limit: limit, offset: offset]) do
      {:ok, %{records: records, count: count}} ->
        acc = acc ++ records
        got = length(acc)

        if records == [] or got >= count or got >= max,
          do: {:ok, %{records: acc, count: count, truncated?: count > got}},
          else: all_pages(ctx, module, opts, max, got, acc)

      {:error, _} = error ->
        error
    end
  end

  @doc "A record by `{:id, id}` or `{:key, lookup_key_value}`."
  @spec get(Context.t(), module() | nil, Host.ref()) :: {:ok, struct()} | {:error, term()}
  def get(ctx, resource \\ nil, ref), do: Host.impl().get(ctx, module(ctx, resource), ref)

  @doc "Creates a record from `params` (attribute name to value)."
  @spec create(Context.t(), module() | nil, map()) :: {:ok, struct()} | {:error, term()}
  def create(ctx, resource \\ nil, params),
    do: Host.impl().create(ctx, module(ctx, resource), params)

  @doc "Updates `record` with `params`."
  @spec update(Context.t(), struct(), map()) :: {:ok, struct()} | {:error, term()}
  def update(ctx, %resource{} = record, params),
    do: Host.impl().update(ctx, resource, record, params)

  @doc "Deletes `record`."
  @spec delete(Context.t(), struct()) :: :ok | {:error, term()}
  def delete(ctx, %resource{} = record), do: Host.impl().delete(ctx, resource, record)

  @doc "The versions of the record with `id`, newest first."
  @spec versions(Context.t(), module() | nil, term()) :: {:ok, list()} | {:error, term()}
  def versions(ctx, resource \\ nil, id), do: Host.impl().versions(ctx, module(ctx, resource), id)

  @doc "Restores the record `version` holds."
  @spec restore(Context.t(), module() | nil, struct()) :: {:ok, struct()} | {:error, term()}
  def restore(ctx, resource \\ nil, version),
    do: Host.impl().restore(ctx, module(ctx, resource), version)

  @doc "An error as `%{field, message}`, for showing it on the field it names."
  @spec field_errors(term()) :: [%{field: String.t() | nil, message: String.t()}]
  def field_errors(error), do: Host.impl().field_errors(error)

  defp module(_ctx, resource) when is_atom(resource) and not is_nil(resource), do: resource
  defp module(%Context{resource: %{module: module}}, nil), do: module

  defp module(%Context{}, nil),
    do: raise(ArgumentError, "no resource given, and the context belongs to none")
end
