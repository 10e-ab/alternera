defmodule AlterneraWeb.ResourcesLive.Search do
  @moduledoc """
  The search of `AlterneraWeb.ResourcesLive`: the advanced query
  builder's events, and saved searches.

  ## The query builder

  The page draws the Search page's query builder
  (`AlterneraWeb.Components.AdvancedSearch`) with the resource's fields
  (`Resources.Query.fields/1`), and edits the query it shows, the draft,
  with `Alternera.Search.QueryHelper` as the Search page does
  (`builder_event/4`, the events in `builder_events/0`). The draft runs when
  the reader presses Search (`advanced_search`), which puts it in the URL.

  ## Saved searches

  A saved search is an `Alternera.Search.SavedSearch` under the
  resource's own search type (`Resources.Query.search_type/1`), so the
  Search page and its MCP tools never list it; `Mcp.ResourceSearchTools`
  reads, writes and runs it over MCP, storing what `attributes/3` stores.
  It is owned and shared as every saved search is: the owner changes or
  deletes it, a shared one is
  read by every member of the tenant. It keeps everything the list shows
  but the page: `search_mode` and `simple_query` as the Search page writes
  them, the table layout it links (`table_layout_id`), and in
  `query_structure`

      %{"query" => advanced query | nil, "search_in" => [column],
        "sort" => [column, "asc" | "desc"] | nil, "view" => "table" | "tree",
        "group_by" => [column]}

  Loading one puts all of that in the URL with `saved` naming it; the page
  marks the search changed while what shows differs from it (`modified?/3`).
  """

  require Ash.Query
  require Logger

  alias Alternera.Resources.Query
  alias Alternera.Search.QueryEncoder
  alias Alternera.Search.QueryHelper
  alias Alternera.Search.SavedSearch
  alias AlterneraWeb.ResourcesLive.Grid

  @builder_events ~w(add_condition remove_condition update_condition_field
                     update_condition_operator update_condition_value toggle_combinator
                     toggle_group_not toggle_condition_enabled toggle_group_enabled add_group
                     remove_group reorder_condition move_condition clear_advanced_query)

  @doc "The query builder's events that edit the draft."
  @spec builder_events() :: [String.t()]
  def builder_events, do: @builder_events

  @doc """
  The draft the builder starts from: the query in the URL, or one empty
  condition on the resource's default field.
  """
  @spec draft(map(), Grid.state()) :: map()
  def draft(_entry, %{query: %{} = query}), do: query
  def draft(entry, _state), do: empty(entry)

  defp empty(entry) do
    field = Query.default_field(entry)

    QueryHelper.add_condition_with_value(
      QueryHelper.default_query(),
      "",
      field,
      first_operator(entry, field),
      ""
    )
  end

  defp first_operator(entry, field) do
    case Query.fields(entry)[field] do
      %{operators: [first | _]} -> first
      _ -> "eq"
    end
  end

  @doc "The draft after the builder event `event`."
  @spec builder_event(map(), String.t(), map(), map()) :: map()
  def builder_event(entry, "add_condition", %{"path" => path}, draft) do
    field = Query.default_field(entry)
    QueryHelper.add_condition_with_value(draft, path, field, first_operator(entry, field), "")
  end

  def builder_event(_entry, "remove_condition", %{"path" => path, "index" => index}, draft),
    do: QueryHelper.remove_condition(draft, path, int(index))

  def builder_event(
        entry,
        "update_condition_field",
        %{"path" => path, "index" => index} = p,
        draft
      ) do
    field = p["field"] || ""

    if Map.has_key?(Query.fields(entry), field) do
      draft
      |> QueryHelper.update_condition_field(path, int(index), field)
      |> QueryHelper.update_condition_operator(path, int(index), first_operator(entry, field))
    else
      Logger.warning("Resource search: ignoring the unknown field #{inspect(field)}")
      draft
    end
  end

  def builder_event(
        _entry,
        "update_condition_operator",
        %{"path" => path, "index" => index} = p,
        draft
      ),
      do: QueryHelper.update_condition_operator(draft, path, int(index), p["operator"] || "")

  def builder_event(
        _entry,
        "update_condition_value",
        %{"path" => path, "index" => index} = p,
        draft
      ) do
    value =
      case p["value"] do
        values when is_list(values) -> Enum.join(values, ",")
        value when is_binary(value) -> value
        _ -> ""
      end

    QueryHelper.update_condition_value(draft, path, int(index), value)
  end

  def builder_event(_entry, "toggle_combinator", %{"path" => path}, draft),
    do: QueryHelper.toggle_combinator(draft, path)

  def builder_event(_entry, "toggle_group_not", %{"path" => path}, draft),
    do: QueryHelper.toggle_group_not(draft, path)

  def builder_event(
        _entry,
        "toggle_condition_enabled",
        %{"path" => path, "index" => index},
        draft
      ),
      do: QueryHelper.toggle_condition_enabled(draft, path, int(index))

  def builder_event(_entry, "toggle_group_enabled", %{"path" => path}, draft),
    do: QueryHelper.toggle_group_enabled(draft, path)

  def builder_event(_entry, "add_group", %{"path" => path}, draft),
    do: QueryHelper.add_group(draft, path)

  def builder_event(_entry, "remove_group", %{"path" => path}, draft),
    do: QueryHelper.remove_group(draft, path)

  def builder_event(
        _entry,
        "reorder_condition",
        %{"path" => path, "from_index" => from, "to_index" => to},
        draft
      ),
      do: QueryHelper.reorder_condition(draft, path, from, to)

  def builder_event(
        _entry,
        "move_condition",
        %{"from_path" => from_path, "to_path" => to_path, "from_index" => from, "to_index" => to},
        draft
      ),
      do: QueryHelper.move_condition(draft, from_path, to_path, from, to)

  def builder_event(entry, "clear_advanced_query", _params, _draft), do: empty(entry)

  def builder_event(_entry, event, params, draft) do
    Logger.warning("Resource search: ignoring #{inspect(event)} (#{inspect(params)})")
    draft
  end

  defp int(value) when is_integer(value), do: value

  defp int(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> -1
    end
  end

  defp int(_value), do: -1

  # -- saved searches --------------------------------------------------------

  @doc "The saved searches of `entry` the viewer may read: their own and the shared ones."
  @spec list(map(), map() | nil, String.t() | nil) :: [struct()]
  def list(_entry, nil, _tenant_id), do: []
  def list(_entry, _user, nil), do: []

  def list(entry, user, tenant_id) do
    type = Query.search_type(entry)

    SavedSearch
    |> Ash.Query.filter(search_type == ^type and (user_id == ^user.id or shared == true))
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, searches} ->
        searches

      {:error, error} ->
        Logger.error(
          "Resource search: could not list the saved searches of #{type}: #{inspect(error)}"
        )

        []
    end
  end

  @doc "Whether `user` owns `saved`, and so may change or delete it."
  @spec owned?(struct() | nil, map()) :: boolean()
  def owned?(%SavedSearch{user_id: user_id}, %{id: user_id}) when not is_nil(user_id), do: true
  def owned?(_saved, _user), do: false

  @doc "Whether saved searches can be shared: the gate the Search page's sharing has."
  @spec sharing_enabled?() :: boolean()
  def sharing_enabled?, do: Alternera.Licensing.feature_enabled?(:multi_tenant)

  @doc "What a saved search keeps of `state`, as `create/5` and `update/6` write it."
  @spec attributes(map(), Grid.state(), String.t() | nil) :: map()
  def attributes(_entry, state, layout_id) do
    %{
      search_mode: to_string(state.mode),
      simple_query: if(state.mode == :simple, do: state.q),
      query_structure: %{
        "query" => if(state.mode == :advanced, do: state.query),
        "search_in" => state.search_in,
        "sort" =>
          case state.sort do
            {field, dir} -> [field, to_string(dir)]
            nil -> nil
          end,
        "view" => to_string(state.view),
        "group_by" => state.group_by
      },
      table_layout_id: layout_id
    }
  end

  @doc """
  The URL parameters that show `saved`: its search, sort, view and table
  layout, from the first page.
  """
  @spec params(map(), struct()) :: map()
  def params(entry, saved) do
    structure = saved.query_structure || %{}

    params =
      %{
        "saved" => saved.id,
        "in" => Enum.join(List.wrap(structure["search_in"]), ","),
        "view" => structure["view"] || "table",
        "group" => group_param(structure["group_by"])
      }
      |> Map.merge(sort_params(structure["sort"]))
      |> Map.merge(layout_params(saved.table_layout_id))
      |> Map.merge(search_params(saved.search_mode, structure["query"], saved.simple_query))

    # Parsed and written again, so the defaults drop out as the page's own
    # links leave them out.
    Grid.to_params(entry, Grid.parse(entry, params))
  end

  defp group_param(group_by) do
    case List.wrap(group_by) do
      [] -> "none"
      fields -> Enum.join(fields, ",")
    end
  end

  defp sort_params([field, dir]), do: %{"sort" => field, "dir" => dir}
  defp sort_params(_none), do: %{}

  defp layout_params(nil), do: %{}
  defp layout_params(layout_id), do: %{"table_layout" => layout_id}

  defp search_params("advanced", %{} = query, _simple),
    do: %{"mode" => "advanced", "adv" => QueryEncoder.encode(query)}

  defp search_params("advanced", _none, _simple), do: %{"mode" => "advanced"}
  defp search_params(_mode, _query, simple), do: %{"q" => simple || ""}

  @doc """
  Whether what `state` shows differs from `saved` (the layout aside, which
  has its own unsaved mark).
  """
  @spec modified?(map(), Grid.state(), struct() | nil) :: boolean()
  def modified?(_entry, _state, nil), do: false

  def modified?(entry, state, saved) do
    comparable = &Map.drop(&1, ["saved", "page", "table_layout"])
    comparable.(Grid.to_params(entry, state)) != comparable.(params(entry, saved))
  end

  @doc "Saves `state` as a new search named `name`."
  @spec create(map(), Grid.state(), map(), map(), String.t() | nil) ::
          {:ok, struct()} | {:error, term()}
  def create(entry, state, form, %{user: user, tenant_id: tenant_id}, layout_id) do
    attrs =
      entry
      |> attributes(state, layout_id)
      |> Map.merge(form_attributes(form))
      |> Map.merge(%{
        search_type: Query.search_type(entry),
        tenant_id: tenant_id,
        user_id: user.id
      })

    case SavedSearch.create(attrs, actor: user, tenant: tenant_id) do
      {:ok, saved} ->
        {:ok, saved}

      {:error, error} ->
        Logger.error(
          "Resource search: could not save a search of #{entry.name}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Saves `state` into the viewer's own `saved`, with the name, description
  and sharing of the dialog's `form`, in one write.
  """
  @spec update(map(), Grid.state(), struct(), map(), map(), String.t() | nil) ::
          {:ok, struct()} | {:error, term()}
  def update(entry, state, saved, form, %{user: user, tenant_id: tenant_id}, layout_id) do
    attrs = entry |> attributes(state, layout_id) |> Map.merge(form_attributes(form))

    case SavedSearch.update(saved, attrs, actor: user, tenant: tenant_id) do
      {:ok, saved} ->
        {:ok, saved}

      {:error, error} ->
        Logger.error(
          "Resource search: could not update saved search #{saved.id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc "Deletes the viewer's own `saved`."
  @spec delete(struct(), map()) :: :ok | {:error, term()}
  def delete(saved, %{user: user, tenant_id: tenant_id}) do
    case SavedSearch.destroy(saved, actor: user, tenant: tenant_id) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error(
          "Resource search: could not delete saved search #{saved.id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # What the save dialog sets: the name, the description and the sharing.
  defp form_attributes(form) do
    %{
      name: String.trim(form["name"] || ""),
      description: blank_to_nil(form["description"]),
      shared: form["shared"] == "true" and sharing_enabled?()
    }
  end

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: String.trim(value)
  end

  defp blank_to_nil(_value), do: nil
end
