defmodule AlterneraProxyWeb.Search.TableLayouts do
  @moduledoc """
  The Search page's table layouts: which results-table columns show, in
  what order and how wide (`AlterneraProxy.Search.TableLayout`).

  The page holds the layout list for the current type, the selected layout
  (nil: the built-in columns), the columns on screen (`:table_columns`, nil
  while they are the built-in ones untouched) and whether those differ from
  the selected layout (`:table_layout_modified`), with the fit mode
  (`:table_fit`, `window` or `scroll`) and the fill column (`:table_fill`,
  nil for the type's default). An edit — a column shown, hidden, moved or
  resized, the fit or the fill changed — changes only what is on screen
  until the user saves it, into the selected layout or as a new one.

  The columns reach the browser as one JSON attribute on the table
  (`alternera_expandable_table/1`'s `layout`), which the LayoutTable hook
  turns into CSS. The rows are streamed, so a change that re-rendered them
  would mean running the search again; this way it re-sends one attribute.

  The selection lives in the URL as `table_layout`: a layout id, `default`
  for the built-in columns, or nothing for the viewer's own default
  (`TableLayoutDefault`). A saved search links a layout, and loading it
  selects that layout when the viewer may read it.
  """

  import Phoenix.Component, only: [assign: 3]
  import AlterneraProxyWeb.NotificationHelpers
  require Ash.Query
  require Logger

  alias AlterneraProxy.Search.{TableLayout, TableLayoutDefault}

  @param "table_layout"
  @builtin_param "default"
  @widths_event "table_column_widths"

  @events ~w(
    open_columns_modal close_columns_modal select_table_layout
    toggle_table_column move_table_column reorder_table_columns
    table_column_widths discard_table_layout_changes save_table_layout
    save_table_layout_as delete_table_layout set_default_table_layout
    clear_default_table_layout set_table_fit set_table_fill
    cancel_columns_modal save_table_layout_changes
  )

  @fits ~w(window scroll)

  # A layout's `fill_column` when the user turned the fill off: every column
  # keeps its width and the rows may end short of the window.
  @no_fill "none"

  @doc "The URL parameter that carries the selection."
  def param, do: @param

  @doc "The event the table's LayoutTable hook pushes widths with."
  def widths_event, do: @widths_event

  @doc "The events `handle_event/3` answers."
  def events, do: @events

  @doc "Whether the type offers layouts at all."
  def available?(target), do: table_columns(target) != []

  @doc """
  The page's starting state, then the layouts of the current type
  (`load/1`). The selection itself follows the URL (`sync_param/2`).
  """
  def init(socket) do
    socket
    |> assign(:show_columns_modal, false)
    |> assign(:columns_modal_snapshot, nil)
    |> assign(:columns_modal_save_as, false)
    |> assign(:table_builtin_shown, nil)
    |> assign(:unreadable_table_layout, nil)
    |> load()
  end

  @doc """
  Reads the layouts and the viewer's default for the current tenant and
  type, and falls back to the built-in columns. Run on mount and again
  when the type or the tenant changes.
  """
  def load(socket) do
    %{target: target, current_user: user, current_tenant_id: tenant_id} = socket.assigns
    layouts = list_layouts(target, user, tenant_id)

    socket
    |> assign(:table_layouts, layouts)
    |> assign(:table_layout_default_id, default_layout_id(target, user, tenant_id, layouts))
    |> select(nil)
  end

  @doc """
  Selects the layout the URL names, unless it is selected already (which
  keeps unsaved edits through the page's own URL patches).
  """
  def sync_param(socket, value) do
    {socket, wanted} = readable(socket, wanted_layout_id(socket, value))

    if wanted == selected_id(socket) do
      socket
    else
      select(socket, find_layout(socket, wanted))
    end
  end

  # A layout the viewer cannot read (another user's personal one, a deleted
  # one) is the built-in columns, warned about once rather than on every
  # URL patch that still carries it.
  defp readable(socket, nil), do: {socket, nil}

  defp readable(socket, id) do
    cond do
      find_layout(socket, id) ->
        {socket, id}

      socket.assigns.unreadable_table_layout == id ->
        {socket, nil}

      true ->
        Logger.warning(
          "[Search] Table layout #{id} is not one this viewer can read; using the built-in columns"
        )

        {assign(socket, :unreadable_table_layout, id), nil}
    end
  end

  @doc "The `table_layout` value for the URL; nil when the viewer's default says it."
  def url_value(socket) do
    selected = selected_id(socket)

    cond do
      selected == socket.assigns.table_layout_default_id -> nil
      selected == nil -> @builtin_param
      true -> selected
    end
  end

  @doc """
  Selects the layout a saved search links, when the viewer may read it;
  otherwise the selection stays as it is.
  """
  def select_linked(socket, nil), do: socket

  def select_linked(socket, layout_id) do
    case find_layout(socket, layout_id) do
      nil -> socket
      layout -> select(socket, layout)
    end
  end

  @doc "The selected layout's id, for a saved search to link; nil for the built-in columns."
  def selected_id(socket) do
    case socket.assigns.table_layout do
      %TableLayout{id: id} -> id
      nil -> nil
    end
  end

  @doc """
  The table's `layout` attribute: the columns on screen, the fit and the
  column that fills as JSON, or nil for the built-in columns untouched.
  """
  def layout_json(target, columns, fit, fill)

  def layout_json(_target, nil, _fit, _fill), do: nil

  def layout_json(target, columns, fit, fill) do
    registry = table_columns(target)
    by_key = Map.new(registry, &{&1.key, &1})
    shown = Enum.filter(columns, &Map.has_key?(by_key, &1["key"]))
    shown_keys = MapSet.new(shown, & &1["key"])

    Jason.encode!(%{
      columns:
        Enum.map(shown, fn column ->
          %{key: column["key"], width: column["width"], display: by_key[column["key"]].display}
        end),
      hidden: for(%{key: key} <- registry, key not in shown_keys, do: key),
      fit: fit,
      fill: fill_key(target, columns, fill)
    })
  end

  @doc """
  The column that fills the width the others leave: none when the user
  turned the fill off, else the chosen one while it shows, else the type's
  default fill column while that shows, else none (the shown columns keep
  their widths and the row ends short).
  """
  def fill_key(target, columns, fill, builtin_shown \\ nil) do
    shown = MapSet.new(on_screen(target, columns, builtin_shown), & &1["key"])
    default = Enum.find_value(table_columns(target), &(Map.get(&1, :fill) && &1.key))

    cond do
      fill == @no_fill -> nil
      fill in shown -> fill
      default in shown -> default
      true -> nil
    end
  end

  @doc """
  The rows of the Columns dialog: every column the type has, each
  `%{key, label, shown?, first_shown?, last_shown?}`: the shown columns in
  their order, then the others sorted by label, so a removed column lands
  where the eye looks for it.
  """
  def dialog_columns(target, table_columns, builtin_shown \\ nil) do
    registry = table_columns(target)
    labels = Map.new(registry, &{&1.key, &1.label})

    shown =
      for %{"key" => key} <- on_screen(target, table_columns, builtin_shown),
          Map.has_key?(labels, key),
          do: key

    hidden =
      for(%{key: key} <- registry, key not in shown, do: key)
      |> Enum.sort_by(&String.downcase(labels[&1]))

    Enum.map(shown, &row(&1, labels, true, shown)) ++
      Enum.map(hidden, &row(&1, labels, false, shown))
  end

  defp row(key, labels, shown?, shown) do
    %{
      key: key,
      label: labels[key],
      shown?: shown?,
      first_shown?: key == List.first(shown),
      last_shown?: key == List.last(shown)
    }
  end

  @doc "Whether the viewer may change or delete the layout."
  def owned?(%TableLayout{user_id: user_id}, %{id: user_id}) when not is_nil(user_id), do: true
  def owned?(_layout, _user), do: false

  @doc "Whether layouts can be shared: the same licensing gate as shared saved searches."
  def sharing_enabled?, do: AlterneraProxy.Licensing.feature_enabled?(:multi_tenant)

  # -- events --

  @doc "Handles the page's layout events (`events/0`); returns the socket."
  def handle_event("open_columns_modal", _params, socket), do: open_modal(socket, false)

  # Use: what the dialog changed stays on screen.
  def handle_event("close_columns_modal", _params, socket), do: close_modal(socket)

  # Cancel (also the dialog's close button, Escape and a click outside):
  # back to what was on screen when it opened, or since the last save in it.
  def handle_event("cancel_columns_modal", _params, socket) do
    case socket.assigns.columns_modal_snapshot do
      nil -> close_modal(socket)
      snapshot -> socket |> restore(snapshot) |> close_modal()
    end
  end

  # The toolbar's Save: into the viewer's own layout at once, else (the
  # built-in columns, a layout shared by someone else) the dialog, at Save
  # as new.
  def handle_event("save_table_layout_changes", params, socket) do
    if owned?(socket.assigns.table_layout, socket.assigns.current_user) do
      handle_event("save_table_layout", params, socket)
    else
      open_modal(socket, true)
    end
  end

  def handle_event("select_table_layout", %{"layout_id" => id}, socket) do
    select(socket, find_layout(socket, blank_to_nil(id)))
  end

  def handle_event("toggle_table_column", %{"key" => key}, socket) do
    columns = columns_on_screen(socket)

    cond do
      not known_key?(socket, key) ->
        socket

      Enum.any?(columns, &(&1["key"] == key)) and length(columns) == 1 ->
        notify_error(socket, "The table needs at least one column")

      Enum.any?(columns, &(&1["key"] == key)) ->
        edit(socket, Enum.reject(columns, &(&1["key"] == key)))

      true ->
        edit(socket, columns ++ [%{"key" => key, "width" => nil}])
    end
  end

  def handle_event("move_table_column", %{"key" => key, "direction" => direction}, socket) do
    columns = columns_on_screen(socket)
    index = Enum.find_index(columns, &(&1["key"] == key))
    to = if direction == "up", do: index && index - 1, else: index && index + 1

    if index && to >= 0 && to < length(columns) do
      {column, rest} = List.pop_at(columns, index)
      edit(socket, List.insert_at(rest, to, column))
    else
      socket
    end
  end

  def handle_event("reorder_table_columns", %{"keys" => keys}, socket) when is_list(keys) do
    columns = columns_on_screen(socket)
    by_key = Map.new(columns, &{&1["key"], &1})
    reordered = for key <- Enum.uniq(keys), column = by_key[key], do: column

    # A list that does not name every shown column is a stale drag (the
    # dialog re-rendered under it); ignore it rather than drop columns.
    if length(reordered) == length(columns) do
      edit(socket, reordered)
    else
      socket
    end
  end

  def handle_event("table_column_widths", %{"widths" => widths} = params, socket)
      when is_map(widths) do
    widths =
      for {key, px} <- widths,
          is_integer(px) and px >= 20 and px <= 4000,
          into: %{},
          do: {key, px}

    socket = remember_builtin_shown(socket, params["shown"])

    case socket.assigns.table_columns do
      # The built-in columns are not edited in place: a width set on them
      # makes the columns showing an unsaved layout, for Save as new.
      nil when widths == %{} ->
        socket

      nil ->
        edit(
          socket,
          Enum.map(columns_on_screen(socket), &Map.put(&1, "width", widths[&1["key"]]))
        )

      columns ->
        updated = Enum.map(columns, &Map.put(&1, "width", Map.get(widths, &1["key"])))
        if updated == columns, do: socket, else: edit(socket, updated)
    end
  end

  def handle_event("set_table_fit", %{"fit" => fit}, socket) when fit in @fits do
    edit(socket, columns_on_screen(socket), fit: fit)
  end

  def handle_event("set_table_fit", params, socket) do
    Logger.warning(
      "[Search] Ignoring a table fit that is neither window nor scroll: #{inspect(params)}"
    )

    socket
  end

  # The arrows on the column that fills turn the fill off; on any other
  # shown column they make it the one.
  def handle_event("set_table_fill", %{"key" => key}, socket) do
    %{target: target, table_fill: fill} = socket.assigns
    columns = columns_on_screen(socket)

    cond do
      not Enum.any?(columns, &(&1["key"] == key)) ->
        socket

      key == fill_key(target, socket.assigns.table_columns, fill) ->
        edit(socket, columns, fill: @no_fill)

      true ->
        edit(socket, columns, fill: key)
    end
  end

  def handle_event("discard_table_layout_changes", _params, socket),
    do: select(socket, socket.assigns.table_layout)

  def handle_event("save_table_layout", _params, socket) do
    %{table_layout: layout, current_user: user, current_tenant_id: tenant_id} = socket.assigns

    if owned?(layout, user) do
      attrs = %{
        columns: columns_on_screen(socket),
        fit: socket.assigns.table_fit,
        fill_column: socket.assigns.table_fill
      }

      case TableLayout.update(layout, attrs, actor: user, tenant: tenant_id) do
        {:ok, updated} ->
          socket
          |> reload_list()
          |> select(updated)
          |> take_snapshot()
          |> notify_info("Saved table layout \"#{updated.name}\"")

        {:error, error} ->
          Logger.error("[Search] Failed to update table layout #{layout.id}: #{inspect(error)}")
          notify_error(socket, "Failed to save the table layout")
      end
    else
      socket
    end
  end

  def handle_event("save_table_layout_as", %{"name" => name} = params, socket) do
    %{target: target, current_user: user, current_tenant_id: tenant_id} = socket.assigns
    shared = params["shared"] == "true" and sharing_enabled?()

    attrs = %{
      name: String.trim(name),
      search_type: target_id(target),
      columns: columns_on_screen(socket),
      fit: socket.assigns.table_fit,
      fill_column: socket.assigns.table_fill,
      shared: shared
    }

    case TableLayout.create(attrs, actor: user, tenant: tenant_id) do
      {:ok, layout} ->
        socket
        |> reload_list()
        |> select(layout)
        |> take_snapshot()
        |> notify_info("Saved table layout \"#{layout.name}\"")

      {:error, error} ->
        Logger.error("[Search] Failed to create table layout: #{inspect(error)}")
        notify_error(socket, "Failed to save the table layout: #{error_message(error)}")
    end
  end

  def handle_event("delete_table_layout", _params, socket) do
    %{table_layout: layout, current_user: user, current_tenant_id: tenant_id} = socket.assigns

    if owned?(layout, user) do
      case TableLayout.destroy(layout, actor: user, tenant: tenant_id) do
        :ok ->
          # The viewer's default goes with the layout (ON DELETE CASCADE).
          socket
          |> load()
          |> take_snapshot()
          |> notify_info("Deleted table layout \"#{layout.name}\"")

        {:error, error} ->
          Logger.error("[Search] Failed to delete table layout #{layout.id}: #{inspect(error)}")
          notify_error(socket, "Failed to delete the table layout")
      end
    else
      socket
    end
  end

  def handle_event("set_default_table_layout", _params, socket) do
    %{target: target, current_user: user, current_tenant_id: tenant_id} = socket.assigns

    case socket.assigns.table_layout do
      %TableLayout{id: id, name: name} ->
        case TableLayoutDefault.set(target_id(target), id, actor: user, tenant: tenant_id) do
          {:ok, _default} ->
            socket
            |> assign(:table_layout_default_id, id)
            |> notify_info("\"#{name}\" is now your default table layout")

          {:error, error} ->
            Logger.error("[Search] Failed to set default table layout #{id}: #{inspect(error)}")
            notify_error(socket, "Failed to set the default table layout")
        end

      nil ->
        clear_default(socket)
    end
  end

  def handle_event("clear_default_table_layout", _params, socket), do: clear_default(socket)

  # -- internals --

  defp clear_default(socket) do
    %{target: target, current_user: user, current_tenant_id: tenant_id} = socket.assigns

    result =
      TableLayoutDefault
      |> Ash.Query.filter(search_type == ^target_id(target) and user_id == ^user.id)
      |> Ash.bulk_destroy(:destroy, %{},
        actor: user,
        tenant: tenant_id,
        strategy: [:atomic, :stream],
        return_errors?: true
      )

    case result do
      %Ash.BulkResult{status: :success} ->
        socket
        |> assign(:table_layout_default_id, nil)
        |> notify_info("Your default table layout is now the built-in columns")

      %Ash.BulkResult{errors: errors} ->
        Logger.error("[Search] Failed to clear the default table layout: #{inspect(errors)}")
        notify_error(socket, "Failed to clear the default table layout")
    end
  end

  # The columns on screen: the edited ones, or the built-in ones.
  defp columns_on_screen(socket) do
    %{target: target, table_columns: columns, table_builtin_shown: shown} = socket.assigns
    on_screen(target, columns, shown)
  end

  # The built-in columns are the type's own, without its extras, at their
  # natural widths: those the table reported showing (the template hides some
  # below a breakpoint), or all of them before it has.
  defp on_screen(target, nil, shown) do
    builtin =
      for %{key: key} = column <- table_columns(target),
          not Map.get(column, :extra, false),
          do: key

    keys =
      case shown do
        [_ | _] -> Enum.filter(shown, &(&1 in builtin))
        _ -> builtin
      end

    Enum.map(keys, &%{"key" => &1, "width" => nil})
  end

  defp on_screen(_target, columns, _shown), do: columns

  defp remember_builtin_shown(socket, shown) when is_list(shown) do
    keys = Enum.filter(shown, &is_binary/1)
    if keys == [], do: socket, else: assign(socket, :table_builtin_shown, keys)
  end

  defp remember_builtin_shown(socket, _shown), do: socket

  @snapshot_keys [
    :table_layout,
    :table_columns,
    :table_fit,
    :table_fill,
    :table_layout_modified
  ]

  defp open_modal(socket, save_as?) do
    socket
    |> assign(:show_columns_modal, true)
    |> assign(:columns_modal_save_as, save_as?)
    |> assign(:columns_modal_snapshot, Map.take(socket.assigns, @snapshot_keys))
  end

  defp close_modal(socket) do
    socket
    |> assign(:show_columns_modal, false)
    |> assign(:columns_modal_save_as, false)
    |> assign(:columns_modal_snapshot, nil)
  end

  # After a save or a delete there is nothing to cancel back to before it.
  defp take_snapshot(%{assigns: %{show_columns_modal: true}} = socket),
    do: assign(socket, :columns_modal_snapshot, Map.take(socket.assigns, @snapshot_keys))

  defp take_snapshot(socket), do: socket

  # A layout deleted since the snapshot is not selected again.
  defp restore(socket, snapshot) do
    snapshot =
      case snapshot.table_layout do
        %TableLayout{id: id} ->
          if Enum.any?(socket.assigns.table_layouts, &(&1.id == id)),
            do: snapshot,
            else: %{
              snapshot
              | table_layout: nil,
                table_columns: nil,
                table_layout_modified: false
            }

        nil ->
          snapshot
      end

    Enum.reduce(snapshot, socket, fn {key, value}, acc -> assign(acc, key, value) end)
  end

  # `opts` changes the fit or the fill along with the columns.
  defp edit(socket, columns, opts \\ []) do
    fit = Keyword.get(opts, :fit, socket.assigns.table_fit)
    fill = Keyword.get(opts, :fill, socket.assigns.table_fill)

    if builtin_again?(socket, columns, fit, fill) do
      select(socket, nil)
    else
      socket
      |> assign(:table_columns, columns)
      |> assign(:table_fit, fit)
      |> assign(:table_fill, fill)
      |> assign(:table_layout_modified, {columns, fit, fill} != saved(socket))
    end
  end

  # An edit of the built-in columns that brings them back as they were (a
  # width reset, a column hidden and shown again in its place) is the
  # built-in columns again, with nothing to save.
  defp builtin_again?(%{assigns: %{table_layout: nil}} = socket, columns, fit, fill) do
    %{target: target, table_builtin_shown: shown} = socket.assigns
    builtin = on_screen(target, nil, shown)

    columns == builtin and fit == "window" and
      fill_key(target, columns, fill) == fill_key(target, builtin, nil)
  end

  defp builtin_again?(_socket, _columns, _fit, _fill), do: false

  # What the selected layout holds, in the shape `edit/3` compares; the
  # built-in columns are nil columns, fitted to the window, filled by the
  # type's default.
  defp saved(socket) do
    case socket.assigns.table_layout do
      %TableLayout{} = layout ->
        {known_columns(socket, layout.columns), layout.fit, layout.fill_column}

      nil ->
        {nil, "window", nil}
    end
  end

  defp select(socket, layout) do
    {columns, fit, fill} =
      case layout do
        %TableLayout{} -> {known_columns(socket, layout.columns), layout.fit, layout.fill_column}
        nil -> {nil, "window", nil}
      end

    socket
    |> assign(:table_layout, layout)
    |> assign(:table_columns, columns)
    |> assign(:table_fit, fit)
    |> assign(:table_fill, fill)
    |> assign(:table_layout_modified, false)
  end

  # A layout saved before a column was removed (or naming the Dir column
  # where it does not exist) keeps its other columns.
  defp known_columns(socket, columns) do
    Enum.filter(columns, &known_key?(socket, &1["key"]))
  end

  defp known_key?(socket, key) do
    Enum.any?(table_columns(socket.assigns.target), &(&1.key == key))
  end

  defp reload_list(socket) do
    %{target: target, current_user: user, current_tenant_id: tenant_id} = socket.assigns
    assign(socket, :table_layouts, list_layouts(target, user, tenant_id))
  end

  defp wanted_layout_id(_socket, @builtin_param), do: nil

  defp wanted_layout_id(socket, value) when value in [nil, ""],
    do: socket.assigns.table_layout_default_id

  defp wanted_layout_id(_socket, id) when is_binary(id), do: id

  defp find_layout(_socket, nil), do: nil

  defp find_layout(socket, id), do: Enum.find(socket.assigns.table_layouts, &(&1.id == id))

  defp list_layouts(_target, nil, _tenant_id), do: []
  defp list_layouts(_target, _user, nil), do: []

  defp list_layouts(target, user, tenant_id) do
    if available?(target) do
      # The policy would also let a super admin read everyone's personal
      # layouts; the page offers the viewer's own and the shared ones.
      TableLayout
      |> Ash.Query.filter(
        search_type == ^target_id(target) and (user_id == ^user.id or shared == true)
      )
      |> Ash.Query.sort(name: :asc)
      |> Ash.read(actor: user, tenant: tenant_id)
      |> case do
        {:ok, layouts} ->
          layouts

        {:error, error} ->
          Logger.error("[Search] Failed to load table layouts: #{inspect(error)}")
          []
      end
    else
      []
    end
  end

  defp default_layout_id(_target, _user, _tenant_id, []), do: nil

  defp default_layout_id(target, user, tenant_id, layouts) do
    TableLayoutDefault
    |> Ash.Query.filter(search_type == ^target_id(target) and user_id == ^user.id)
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, [%{table_layout_id: id} | _]} ->
        # A default that is no longer readable (unshared by its owner) is
        # no default.
        if Enum.any?(layouts, &(&1.id == id)), do: id

      {:ok, []} ->
        nil

      {:error, error} ->
        Logger.error("[Search] Failed to load the default table layout: #{inspect(error)}")
        nil
    end
  end

  defp target_id(%{id: id}), do: id
  defp target_id(target) when is_atom(target), do: target.id()

  defp table_columns(%{table_columns: columns}), do: columns
  defp table_columns(target) when is_atom(target), do: target.table_columns()

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
