defmodule AlterneraProxyWeb.ResourcesLive.Grid do
  @moduledoc """
  The record grid of `AlterneraProxyWeb.ResourcesLive`: the URL parameters
  that hold its sort, page and filter, the columns, the text of a cell, and
  the lookup keys a `belongs_to` column shows in place of the target's id.

  The URL parameters are `sort` and `dir` (a list field, `asc` or `desc`),
  `page` (from 1) and `field`, `op` and `value` for the filter. Anything
  else in them is ignored, and a sort or filter field must be a public
  attribute, so a hand-written URL reaches `Resources.Records.list/3` only
  as the page could have sent it.
  """

  alias AlterneraProxy.Resources.Records
  alias AlterneraProxy.Resources.Registry
  alias Ash.Resource.Info

  @per_page 50
  @ops [
    {"equals", "eq"},
    {"contains", "contains"},
    {"greater than", "gt"},
    {"at least", "gte"},
    {"less than", "lt"},
    {"at most", "lte"}
  ]
  @op_values Enum.map(@ops, &elem(&1, 1))

  @typedoc "The grid's state, as the URL holds it."
  @type state :: %{
          sort: {String.t(), :asc | :desc} | nil,
          page: pos_integer(),
          filter: %{field: String.t(), op: String.t(), value: String.t()} | nil
        }

  @doc "Records per page."
  @spec per_page() :: pos_integer()
  def per_page, do: @per_page

  @doc "The filter operators as `{label, value}`."
  @spec ops() :: [{String.t(), String.t()}]
  def ops, do: @ops

  @doc "The grid state the URL parameters `params` hold for `entry`."
  @spec parse(Registry.entry(), map()) :: state()
  def parse(entry, params) do
    fields = Enum.map(entry.list_fields, &to_string/1)
    public = entry |> public_attributes() |> Enum.map(&to_string(&1.name))

    sort =
      if params["sort"] in fields,
        do: {params["sort"], if(params["dir"] == "desc", do: :desc, else: :asc)}

    filter =
      with field when is_binary(field) <- params["field"],
           true <- field in public,
           value when is_binary(value) <- params["value"],
           value = String.trim(value),
           true <- value != "" do
        %{
          field: field,
          op: if(params["op"] in @op_values, do: params["op"], else: "eq"),
          value: value
        }
      else
        _ -> nil
      end

    %{sort: sort, page: page(params["page"]), filter: filter}
  end

  defp page(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp page(_value), do: 1

  @doc "The URL parameters of `state`, without the defaults."
  @spec to_params(state()) :: map()
  def to_params(state) do
    sort =
      case state.sort do
        {field, dir} -> %{"sort" => field, "dir" => to_string(dir)}
        nil -> %{}
      end

    filter =
      case state.filter do
        %{field: field, op: op, value: value} -> %{"field" => field, "op" => op, "value" => value}
        nil -> %{}
      end

    page = if state.page > 1, do: %{"page" => to_string(state.page)}, else: %{}
    sort |> Map.merge(filter) |> Map.merge(page)
  end

  @doc """
  The sort after a click on the heading of `field`: ascending first, then
  the other way round.
  """
  @spec toggle_sort(state(), String.t()) :: state()
  def toggle_sort(%{sort: {field, :asc}} = state, field),
    do: %{state | sort: {field, :desc}, page: 1}

  def toggle_sort(state, field), do: %{state | sort: {field, :asc}, page: 1}

  @doc """
  The options for `Resources.Records.list/3`. A filter on a `belongs_to`
  attribute takes the target's lookup key and is resolved to its id here:
  `:no_match` when no record has that key, so the grid shows none.
  """
  @spec list_opts(Registry.entry(), map(), state()) :: {:ok, keyword()} | :no_match
  def list_opts(entry, ctx, state) do
    base = [limit: @per_page, offset: (state.page - 1) * @per_page]
    base = if state.sort, do: [{:sort, [state.sort]} | base], else: base

    case state.filter do
      nil ->
        {:ok, base}

      filter ->
        with {:ok, condition} <- condition(entry, ctx, filter),
             do: {:ok, [{:filter, condition} | base]}
    end
  end

  defp condition(entry, ctx, %{field: field, op: op, value: value}) do
    case reference(entry, field) do
      nil ->
        {:ok, %{field => %{"op" => op, "value" => value}}}

      {_rel, target} ->
        case Records.get(target, ctx, {:key, value}) do
          {:ok, record} -> {:ok, %{field => Map.get(record, primary_key(target))}}
          {:error, _} -> :no_match
        end
    end
  end

  @doc "The public attributes of `entry`'s resource, the ones a filter may name."
  @spec public_attributes(Registry.entry()) :: [Ash.Resource.Attribute.t()]
  def public_attributes(entry), do: Info.public_attributes(entry.module)

  @doc "A column heading: the attribute's name, humanized (`base_unit_id` is Base unit)."
  @spec heading(atom() | String.t()) :: String.t()
  def heading(field), do: Phoenix.Naming.humanize(field)

  @doc """
  The `belongs_to` relationship whose source attribute is `field`, with the
  registry entry of its target; nil for another attribute, or a target that
  is not hosted.
  """
  @spec reference(Registry.entry(), atom() | String.t()) :: {map(), Registry.entry()} | nil
  def reference(entry, field) do
    field = to_string(field)

    with %{} = rel <-
           Enum.find(Info.relationships(entry.module), fn rel ->
             rel.type == :belongs_to and to_string(rel.source_attribute) == field
           end),
         %{} = target <- Enum.find(Registry.all(), &(&1.module == rel.destination)) do
      {rel, target}
    else
      _ -> nil
    end
  end

  @doc """
  For each `belongs_to` column of `fields`, the lookup key of each target
  record `records` name: `%{attribute => %{id => key}}`. Read as the actor
  reads, one query per column.
  """
  @spec reference_labels(Registry.entry(), map(), list(), [atom()]) :: %{atom() => map()}
  def reference_labels(entry, ctx, records, fields) do
    for field <- fields,
        {rel, target} <- [reference(entry, field)],
        into: %{} do
      ids = records |> Enum.map(&Map.get(&1, field)) |> Enum.reject(&is_nil/1) |> Enum.uniq()
      {field, labels(target, rel, ctx, ids)}
    end
  end

  defp labels(_target, _rel, _ctx, []), do: %{}

  # A belongs_to points at the target's primary key, so its ids are the
  # target's ids.
  defp labels(target, _rel, ctx, ids) do
    case Records.keys(target, ctx, ids) do
      {:ok, keys} -> Map.new(keys, fn {id, key} -> {id, text(key)} end)
      {:error, _logged} -> %{}
    end
  end

  @doc "The text a record's lookup key, or else its id, shows as."
  @spec key_of(Registry.entry(), struct()) :: String.t()
  def key_of(entry, record), do: text(Map.get(record, entry.lookup_key || primary_key(entry)))

  @doc "The primary key attribute of `entry`'s resource."
  @spec primary_key(Registry.entry()) :: atom()
  def primary_key(entry), do: hd(Info.primary_key(entry.module))

  @doc "A value as a cell shows it."
  @spec text(term()) :: String.t()
  def text(nil), do: ""
  def text(%Decimal{} = value), do: Decimal.to_string(value, :normal)
  def text(%Date{} = value), do: Date.to_iso8601(value)
  def text(%DateTime{} = value), do: DateTime.to_iso8601(value)
  def text(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  def text(%Time{} = value), do: Time.to_iso8601(value)
  def text(value) when is_binary(value), do: value
  def text(value) when is_boolean(value), do: if(value, do: "yes", else: "no")
  def text(value) when is_atom(value) or is_number(value), do: to_string(value)
  def text(%Ash.CiString{} = value), do: to_string(value)

  def text(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _} -> inspect(value)
    end
  end

  @doc "The number of pages `count` records fill."
  @spec total_pages(non_neg_integer()) :: pos_integer()
  def total_pages(count), do: max(1, div(count + @per_page - 1, @per_page))
end
