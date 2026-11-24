defmodule AlterneraProxyWeb.ResourcesLive.Grid do
  @moduledoc """
  The record list of `AlterneraProxyWeb.ResourcesLive`: the URL parameters
  that hold its state, the columns, the text of a cell, and the lookup keys
  a `belongs_to` column shows in place of the target's id.

  The state, every part of it in the URL so a link or a reload shows the
  same list:

    * `sort` and `dir`: a public attribute, `asc` or `desc`;
    * `page` (from 1), for the table;
    * the search: `q` (the simple search's text) and `in` (the columns it
      looks in, comma-separated; left out while they are the default,
      `Resources.Query.default_search_in/1`), or `mode=advanced` with `adv`,
      the advanced query structure as `AlterneraProxy.Search.QueryEncoder`
      writes it;
    * `view=tree` and `group` (the columns the tree groups by,
      comma-separated, `none` for no grouping; left out while they are the
      default, `ResourcesLive.Tree.default_group_by/1`), or `view=<id>`, a
      view the resource's package declares (`view :id, "Label", M` in its
      `ui`; `{:view, id}` here);
    * `saved`, the saved search the list came from, and `table_layout`
      (`AlterneraProxyWeb.Search.TableLayouts`).

  Anything else is ignored, and every column a parameter names must be a
  public attribute, so a hand-written URL reaches `Resources.Records.list/3`
  only as the page could have sent it.
  """

  alias AlterneraProxy.Resources.Query
  alias AlterneraProxy.Resources.Records
  alias AlterneraProxy.Resources.Registry
  alias AlterneraProxy.Search.QueryEncoder
  alias Ash.Resource.Info

  @per_page 50
  @no_group "none"

  @typedoc "The list's state, as the URL holds it."
  @type state :: %{
          sort: {String.t(), :asc | :desc} | nil,
          page: pos_integer(),
          mode: :simple | :advanced,
          q: String.t(),
          search_in: [String.t()],
          query: map() | nil,
          view: :table | :tree | {:view, atom()},
          group_by: [String.t()],
          saved: String.t() | nil,
          layout: String.t() | nil
        }

  @typedoc "A column of the table: an attribute, its heading and its `data-col-id`."
  @type column :: %{field: atom(), key: String.t(), label: String.t(), builtin?: boolean()}

  @doc "Records per page."
  @spec per_page() :: pos_integer()
  def per_page, do: @per_page

  @doc "The grid state the URL parameters `params` hold for `entry`."
  @spec parse(Registry.entry(), map()) :: state()
  def parse(entry, params) do
    public = entry |> public_attributes() |> Enum.map(&to_string(&1.name))

    sort =
      if params["sort"] in public,
        do: {params["sort"], if(params["dir"] == "desc", do: :desc, else: :asc)}

    {mode, query} =
      with "advanced" <- params["mode"],
           {:ok, query} <- decode(params["adv"]) do
        {:advanced, query}
      else
        _ -> {if(params["mode"] == "advanced", do: :advanced, else: :simple), nil}
      end

    %{
      sort: sort,
      page: page(params["page"]),
      mode: mode,
      q: if(is_binary(params["q"]), do: params["q"], else: ""),
      search_in: columns_param(params["in"], public, Query.default_search_in(entry)),
      query: query,
      view: view_param(params["view"], entry),
      group_by: group_param(params["group"], public, default_group_by(entry)),
      saved: blank_to_nil(params["saved"]),
      layout: blank_to_nil(params["table_layout"])
    }
  end

  defp view_param("tree", _entry), do: :tree

  defp view_param(id, entry) when is_binary(id) do
    case Enum.find(entry.ui.views, &(to_string(&1.id) == id)) do
      nil -> :table
      view -> {:view, view.id}
    end
  end

  defp view_param(_id, _entry), do: :table

  @doc "The declared view `{:view, id}` names, or nil for the table and the tree."
  @spec custom_view(Registry.entry(), state()) :: AlterneraProxy.Resource.Extension.View.t() | nil
  def custom_view(entry, %{view: {:view, id}}), do: Enum.find(entry.ui.views, &(&1.id == id))
  def custom_view(_entry, _state), do: nil

  defp decode(encoded) when is_binary(encoded) and encoded != "" do
    case QueryEncoder.decode(encoded) do
      {:ok, query} when is_map(query) -> {:ok, query}
      _ -> :error
    end
  end

  defp decode(_encoded), do: :error

  defp columns_param(value, public, default) when is_binary(value) do
    case value |> String.split(",", trim: true) |> Enum.filter(&(&1 in public)) |> Enum.uniq() do
      [] -> default
      columns -> columns
    end
  end

  defp columns_param(_value, _public, default), do: default

  defp group_param(@no_group, _public, _default), do: []
  defp group_param(value, public, default), do: columns_param(value, public, default)

  defp page(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp page(_value), do: 1

  defp blank_to_nil(value) when is_binary(value) and value != "", do: value
  defp blank_to_nil(_value), do: nil

  @doc "The URL parameters of `state` for `entry`, without the defaults."
  @spec to_params(Registry.entry(), state()) :: map()
  def to_params(entry, state) do
    [
      case state.sort do
        {field, dir} -> [{"sort", field}, {"dir", to_string(dir)}]
        nil -> []
      end,
      if(state.page > 1, do: [{"page", to_string(state.page)}], else: []),
      search_params(entry, state),
      view_params(state.view),
      group_params(entry, state),
      if(state.saved, do: [{"saved", state.saved}], else: []),
      if(state.layout, do: [{"table_layout", state.layout}], else: [])
    ]
    |> List.flatten()
    |> Map.new()
  end

  defp view_params(:tree), do: [{"view", "tree"}]
  defp view_params({:view, id}), do: [{"view", to_string(id)}]
  defp view_params(:table), do: []

  defp search_params(_entry, %{mode: :advanced, query: query}) do
    [{"mode", "advanced"} | if(query, do: [{"adv", QueryEncoder.encode(query)}], else: [])]
  end

  defp search_params(entry, %{q: q, search_in: search_in}) do
    q = if String.trim(q) == "", do: [], else: [{"q", q}]

    if search_in == Query.default_search_in(entry),
      do: q,
      else: [{"in", Enum.join(search_in, ",")} | q]
  end

  defp group_params(entry, %{group_by: group_by}) do
    cond do
      group_by == default_group_by(entry) -> []
      group_by == [] -> [{"group", @no_group}]
      true -> [{"group", Enum.join(group_by, ",")}]
    end
  end

  @doc """
  The sort after a click on the heading of `field`: ascending first, then
  the other way round. A field that is not a public attribute changes
  nothing.
  """
  @spec toggle_sort(Registry.entry(), state(), String.t()) :: state()
  def toggle_sort(entry, state, field) do
    cond do
      field not in Enum.map(public_attributes(entry), &to_string(&1.name)) -> state
      state.sort == {field, :asc} -> %{state | sort: {field, :desc}, page: 1}
      true -> %{state | sort: {field, :asc}, page: 1}
    end
  end

  @doc "Whether the list is narrowed by a search."
  @spec searching?(state()) :: boolean()
  def searching?(%{mode: :advanced, query: query}), do: query_conditions?(query)
  def searching?(%{q: q}), do: String.trim(q) != ""

  defp query_conditions?(%{} = group) do
    Enum.any?(List.wrap(group["conditions"]), &(is_map(&1) and &1["value"] not in [nil, ""])) or
      Enum.any?(List.wrap(group["groups"]), &query_conditions?/1)
  end

  defp query_conditions?(_query), do: false

  @doc """
  The `:where` and `:sort` options of `Resources.Records.list/3` for
  `state`, or the messages of a search that cannot run.
  """
  @spec search_opts(Registry.entry(), Records.ctx(), state()) ::
          {:ok, keyword()} | {:error, [String.t()]}
  def search_opts(entry, ctx, state) do
    where =
      case state.mode do
        :advanced -> Query.compile(entry, ctx, state.query)
        :simple -> Query.simple(entry, ctx, state.q, state.search_in)
      end

    with {:ok, where} <- where do
      sort = if state.sort, do: [sort: [state.sort]], else: []
      {:ok, [where: where] ++ sort}
    end
  end

  @doc "The options for a page of the table."
  @spec page_opts(state()) :: keyword()
  def page_opts(state), do: [limit: @per_page, offset: (state.page - 1) * @per_page]

  # -- columns ---------------------------------------------------------------

  @doc """
  Every column the table can show: the list fields first (the built-in
  columns), then the resource's other public attributes. A column's key is
  its heading made a slug, as the table's `data-col-id` is.
  """
  @spec columns(Registry.entry()) :: [column()]
  def columns(entry) do
    public = public_attributes(entry)

    builtin =
      Enum.filter(entry.list_fields, fn field -> Enum.any?(public, &(&1.name == field)) end)

    others = for %{name: name} <- public, name not in builtin, do: name

    {columns, _keys} =
      Enum.map_reduce(
        Enum.map(builtin, &{&1, true}) ++ Enum.map(others, &{&1, false}),
        MapSet.new(),
        fn {field, builtin?}, keys ->
          label = heading(field)

          # Two attributes whose headings slug alike (`code` and `Code`) are
          # told apart by the attribute's name.
          label = if MapSet.member?(keys, slug(label)), do: "#{label} (#{field})", else: label
          key = slug(label)
          {%{field: field, key: key, label: label, builtin?: builtin?}, MapSet.put(keys, key)}
        end
      )

    columns
  end

  @doc """
  The table-layout target of `entry` (`AlterneraProxyWeb.Search.TableLayouts`):
  its search type and its columns, the extra ones hidden until a layout
  shows them. The column that fills the row is the first text list field
  after the lookup key.
  """
  @spec layout_target(Registry.entry()) :: %{id: String.t(), table_columns: [map()]}
  def layout_target(entry) do
    columns = columns(entry)
    fill = fill_field(entry)

    %{
      id: Query.search_type(entry),
      table_columns:
        Enum.map(columns, fn column ->
          %{
            key: column.key,
            label: column.label,
            display: "block",
            fill: column.field == fill,
            extra: not column.builtin?
          }
        end)
    }
  end

  defp fill_field(entry) do
    Enum.find(entry.list_fields, fn field ->
      field != entry.lookup_key and
        match?(
          %{type: type} when type in [Ash.Type.String, Ash.Type.CiString],
          Info.attribute(entry.module, field)
        )
    end)
  end

  @doc """
  The columns the table shows for the table-layout columns `layout_columns`
  (`TableLayouts`' `:table_columns`, nil for the built-in ones), in order.
  """
  @spec shown(Registry.entry(), [map()] | nil) :: [column()]
  def shown(entry, nil), do: Enum.filter(columns(entry), & &1.builtin?)

  def shown(entry, layout_columns) do
    by_key = Map.new(columns(entry), &{&1.key, &1})
    for %{"key" => key} <- layout_columns, column = by_key[key], do: column
  end

  @doc """
  The table's own `:col` list: the columns shown first, in their order,
  then the rest. The table renders every column and its LayoutTable hook
  hides the ones the layout does not show, so a layout edit re-renders
  nothing.
  """
  @spec render_columns(Registry.entry(), [map()] | nil) :: [column()]
  def render_columns(entry, layout_columns) do
    shown = shown(entry, layout_columns)
    shown ++ Enum.reject(columns(entry), &(&1 in shown))
  end

  defp slug(label) do
    label |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-")
  end

  @doc """
  The columns of the tree's default grouping: the first reference among
  the list fields, else the first list field that is not the lookup key.
  """
  @spec default_group_by(Registry.entry()) :: [String.t()]
  def default_group_by(entry) do
    reference = Enum.find(entry.list_fields, &reference(entry, &1))
    other = Enum.find(entry.list_fields, &(&1 != entry.lookup_key))

    case reference || other do
      nil -> []
      field -> [to_string(field)]
    end
  end

  # -- references and cells --------------------------------------------------

  @doc "The public attributes of `entry`'s resource, the ones a search may name."
  @spec public_attributes(Registry.entry()) :: [Ash.Resource.Attribute.t()]
  def public_attributes(entry), do: Info.public_attributes(entry.module)

  @doc "A column heading: the attribute's name, humanized (`base_unit_id` is Base unit)."
  @spec heading(atom() | String.t()) :: String.t()
  def heading(field), do: Query.label(field)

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

  @doc "A record's value of `field` as a cell shows it, a reference by its target's key."
  @spec cell(struct(), atom(), map()) :: String.t()
  def cell(record, field, ref_labels) do
    value = Map.get(record, field)

    case Map.get(ref_labels, field) do
      nil -> text(value)
      labels -> Map.get(labels, value) || text(value)
    end
  end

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
