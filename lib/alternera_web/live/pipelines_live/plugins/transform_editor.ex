defmodule AlterneraWeb.PipelinesLive.Plugins.TransformEditor do
  @moduledoc """
  Editor for a Rewrite or Transform step's settings
  (`Alternera.Plugins.Rewrite`, `Alternera.Plugins.Transform`),
  mounted by the pipeline editor once per step. Both plugins use it; the
  step's `plugin` id says which transformation types it offers (head ones
  for Rewrite, body ones for Transform) and `settings["direction"]` which
  side it edits: the side of the step's section, which the pipeline editor
  hands in (there is no direction field; the section is the step's phase).

  It edits the step's list in its stored form, `settings["rewrites"]` for
  Rewrite and `settings["actions"]` (body actions without a `type`) for
  Transform, and hands every change to the pipeline editor with the
  editor base's `put_settings/2` (`use Alternera.Plugin.Editor`, which also
  refuses an event while read-only and logs one it does not know): the
  settings with the new list (the pipeline editor drops `direction`
  again). Rows are addressed by their position in the list.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `plugin`, `settings`, `errors`, `setting_errors`, `tenant_id`,
  `read_only`, `json_paths`
  (`%{request: [...], response: [...]}`, offered as completions for a JSON
  field), `name_hints` (`PipelinesLive.NameHints`: the source exchange's
  header and query parameter names, offered as completions for a name, with
  their masked values shown as a value's placeholder) and `notify`. The
  note that body transformations are off for the tenant is the pipeline
  editor's, under the step.

  Every text field reports as it is typed: its own `phx-change` (`change`,
  debounced 300 ms) inside the pipeline editor's form, whose payload names
  the field that changed in `_target`. A field's value is the text as typed,
  so the server never rewrites it under the caret. A radio reports
  through `update`.

  A Transform step's picker lists the body actions themselves; choosing
  one adds an action of that kind with its fields empty, labelled with the
  action's name. Changing an action's kind is a remove and an add.

  A headers row edits its `add`, `set`, `modify` and `remove`, a query row
  its `add`, `modify` and `remove`, as one input row per entry (a name and
  a value; a name alone for `remove`), added with `entry_add` and removed
  with `entry_remove`. The rows as typed are kept in `:entries` (`%{row =>
  %{"add" => [{name, value}], "set" => [...], "modify" => [...], "remove"
  => [name]}}`) and the stored value is derived from them on every change:
  names trimmed, a row without a name left out, the last of two rows with
  one name kept. The rows as typed are shown for as long as they still
  derive the stored value; once it was changed elsewhere (a version
  restore), the rows are rebuilt from it. Keys of a row the editor does
  not edit are kept as they are.

  Moving a Rewrite step to another section keeps its rows. A row the new
  side does not take (on the response a Rewrite changes headers only,
  `Plugins.Rewrite.types/1`) is flagged where it is, and a notice over the
  list offers to remove them all (`remove_disallowed`); nothing is dropped
  without that click. Saving with a flagged row is refused, as before, with
  the step's error message. Moving it back makes the rows valid again. A
  Transform step's actions work on both sides and are never flagged.

  A stored Transform step may have a source and a target
  (`Plugin.Location`): over the list, **From** and **To**
  (`LocationPicker`), reported through `location`. They show only on a step
  that has one (`:locations?`), and stay for as long as the editor is open,
  since the picker drops a location that is the default: a value moved from
  one place to another is a Set step's now. Likewise `json_set` is no
  longer offered, and a stored one shows and edits like any other action.

  Both plugins cast their settings (`settings: :cast`): an error shows at
  its row, and a source's or target's at its picker, by its key, from the
  host's `setting_errors`, else the plugin's own
  (`Alternera.Plugin.Settings.errors/2`) while the save refused the
  settings.

  Under the list, one note says what a body transformation costs, or that
  the tenant has body transformations off.
  """
  use Alternera.Plugin.Editor

  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias Alternera.Plugin.Editor.HeaderSuggestions
  alias Alternera.Plugin.Editor.LocationPicker
  alias Alternera.Plugin.Editor.RowErrors
  alias Alternera.Plugin.Settings
  alias Alternera.Plugins.Rewrite
  alias Alternera.Plugins.Transform
  alias AlterneraWeb.PipelinesLive.Editor.StepFields

  # The body actions in the order the action select offers them, with the
  # fields each one reads (`Plugins.Transform.Body`).
  @body_actions [
    {"replace", "Replace", ["value"]},
    {"append", "Append", ["value"]},
    {"prepend", "Prepend", ["value"]},
    {"regex_replace", "Regex replace", ["pattern", "replacement"]},
    {"json_set", "JSON set", ["field", "value"]},
    {"json_remove", "JSON remove", ["field"]},
    {"json_rename", "JSON rename", ["field", "to"]},
    {"json_merge", "JSON merge", ["value"]}
  ]

  # Actions a stored step keeps but a new row cannot be: `Plugins.Set` does
  # this job now.
  @stored_only_actions ["json_set"]

  # What makes a step show From and To.
  @location_keys ~w(source target targets)

  # The last segment of a text field's input name, and the transformation
  # field it writes.
  @field_suffixes %{
    "target_host" => "target_host",
    "target_url" => "target_url",
    "new_path" => "new_path",
    "field" => "field",
    "pattern" => "pattern",
    "replacement" => "replacement",
    "to" => "to",
    "value" => "value"
  }

  # The entry lists of a headers or query row: `add` and `modify` are maps
  # of name to value, `remove` a list of names.
  @entry_lists ~w(add set modify remove)
  @entry_types ~w(headers query)

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> update_props(assigns)
      |> assign_new(:editing_in, fn -> nil end)
      |> assign_new(:local_error, fn -> nil end)
      |> assign_new(:entries, fn -> %{} end)
      |> assign_new(:json_paths, fn -> %{} end)
      |> assign_new(:name_hints, fn -> %{} end)
      |> assign_new(:steps_before, fn -> [] end)
      |> assign(:side, side_for(assigns[:settings] || socket.assigns[:settings]))
      |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])

    {:ok, assign(socket, :locations?, locations?(socket))}
  end

  # Once shown, From and To stay: picking the default takes the key out of
  # the settings, and the fields must not vanish under the cursor.
  defp locations?(%{assigns: %{locations?: true}}), do: true

  defp locations?(%{assigns: %{settings: %{} = settings}}),
    do: Enum.any?(@location_keys, &Map.has_key?(settings, &1))

  defp locations?(_socket), do: false

  # The side the step works on. A step without a valid direction (refused
  # on save) is shown as a request step until one is picked.
  defp side_for(%{"direction" => direction}) when direction in ["request", "response"],
    do: direction

  defp side_for(_settings), do: "request"

  # The "Add rewrite..." / "Add action..." picker. The change carries the form's
  # inputs; the picker is named after this step and side.
  def handle_event("add", params, socket) do
    case Map.get(params, "#{socket.assigns.prefix}-add-#{socket.assigns.side}") do
      type when is_binary(type) and type != "" -> add(socket, type)
      _ -> {:noreply, socket}
    end
  end

  # A Transform step's Content type, trimmed; empty drops the setting.
  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) and name == socket.assigns.prefix <> "-content-type" do
    value = params |> Map.fetch!(name) |> String.trim()
    settings = socket.assigns.settings || %{}

    settings =
      if value == "",
        do: Map.delete(settings, "content_type"),
        else: Map.put(settings, "content_type", value)

    {:noreply, put_settings(socket, settings)}
  end

  # A text field's change, as it is typed. The payload carries the whole
  # pipeline form; `_target` names the field that changed.
  def handle_event("change", params, socket) do
    with {:ok, name} <- changed_input(params, socket.assigns),
         {:ok, row, field} <- parse_input_name(name, socket.assigns) do
      typed(socket, row, field, Map.fetch!(params, name))
    else
      :error ->
        Logger.warning("TransformEditor ignored a field change: #{inspect(params)}")
        {:noreply, socket}
    end
  end

  # A Transform step's From or To (`location_picker/1`): the kind select
  # or the name/path field. Both are in the form's payload; `_target` says
  # which changed.
  def handle_event("location", params, socket) do
    %{prefix: prefix, settings: settings} = socket.assigns

    case LocationPicker.changed(params, prefix, settings || %{}, side_for(settings)) do
      {:ok, settings} ->
        {:noreply, put_settings(socket, settings)}

      :error ->
        Logger.warning("TransformEditor ignored a location change: #{inspect(params)}")
        {:noreply, socket}
    end
  end

  # A radio (the target protocol), whose value is in its phx-value-*.
  def handle_event("update", %{"row" => row, "field" => field} = params, socket)
      when field in ["target_protocol"] do
    value = Map.get(params, "value", "")
    change_row(socket, row, &Map.put(&1, field, value))
  end

  # The notice's "Remove them": drops every row the step's direction does
  # not take, and keeps the typed entry rows of the others.
  def handle_event("remove_disallowed", _params, socket) do
    %{plugin: plugin, side: side} = socket.assigns

    kept =
      socket.assigns
      |> transformations()
      |> Enum.with_index()
      |> Enum.reject(fn {row, _at} -> disallowed?(plugin, side, row) end)

    entries =
      kept
      |> Enum.with_index()
      |> Enum.flat_map(fn {{_row, old}, new} ->
        case Map.fetch(socket.assigns.entries, old) do
          {:ok, lists} -> [{new, lists}]
          :error -> []
        end
      end)
      |> Map.new()

    socket |> assign(:entries, entries) |> changed(Enum.map(kept, &elem(&1, 0)))
  end

  def handle_event("remove", %{"row" => row}, socket) do
    list = transformations(socket.assigns)

    case parse_row(row, list) do
      {:ok, at} -> socket |> shift_entries(at) |> changed(List.delete_at(list, at))
      :error -> ignore(socket, "remove", row)
    end
  end

  # "+ Add" (labelled "Add header" / "Add parameter"): an empty input row at the end of one
  # entry list. It stores nothing until it has a name.
  def handle_event("entry_add", %{"row" => row, "list" => list}, socket)
      when list in @entry_lists do
    blank = if list == "remove", do: "", else: {"", ""}
    edit_entries(socket, row, list, fn entries -> {:ok, entries ++ [blank]} end)
  end

  # An input row's bin: the entry goes, from the screen and the stored value.
  def handle_event("entry_remove", %{"row" => row, "list" => list, "entry" => entry}, socket)
      when list in @entry_lists do
    edit_entries(socket, row, list, fn entries ->
      with {:ok, at} <- parse_row(entry, entries), do: {:ok, List.delete_at(entries, at)}
    end)
  end

  # The input a change event is about: `_target`, or, without one, the only
  # field of this step's side among the params.
  defp changed_input(%{"_target" => [name]} = params, _assigns) when is_map_key(params, name),
    do: {:ok, name}

  defp changed_input(params, assigns) do
    case Enum.filter(Map.keys(params), &match?({:ok, _, _}, parse_input_name(&1, assigns))) do
      [name] -> {:ok, name}
      _ -> :error
    end
  end

  # `<prefix>-<side>-<row>-<suffix>` → {row, field}, for this step's side.
  # An entry input's suffix is `<list>-<entry>-name` or `<list>-<entry>-value`;
  # its field is `{:entry, list, entry, part}`.
  defp parse_input_name(name, %{prefix: prefix, side: side}) when is_binary(name) do
    with true <- String.starts_with?(name, "#{prefix}-#{side}-"),
         [row, suffix] <-
           name |> String.replace_prefix("#{prefix}-#{side}-", "") |> String.split("-", parts: 2),
         {:ok, field} <- parse_suffix(suffix) do
      {:ok, row, field}
    else
      _ -> :error
    end
  end

  defp parse_input_name(_name, _assigns), do: :error

  defp parse_suffix(suffix) do
    case String.split(suffix, "-") do
      [list, entry, "name"] when list in @entry_lists ->
        {:ok, {:entry, list, entry, :name}}

      [list, entry, "value"] when list in ["add", "set", "modify"] ->
        {:ok, {:entry, list, entry, :value}}

      _ ->
        Map.fetch(@field_suffixes, suffix)
    end
  end

  defp typed(socket, row, {:entry, list, entry, part}, value) when is_binary(value) do
    edit_entries(socket, row, list, fn entries ->
      with {:ok, at} <- parse_row(entry, entries),
           do: {:ok, List.update_at(entries, at, &put_entry_part(&1, part, value))}
    end)
  end

  defp typed(socket, row, field, value) when is_binary(value) do
    change_row(socket, row, &Map.put(&1, field, value))
  end

  defp typed(socket, row, field, value) do
    Logger.warning(
      "TransformEditor ignored #{field} of row #{row}: #{inspect(value)} is not text"
    )

    {:noreply, socket}
  end

  defp add(socket, "host")
       when socket.assigns.plugin == "rewrite" and socket.assigns.side == "request" do
    list = transformations(socket.assigns)

    if Enum.any?(list, &(&1["type"] == "rewrite_host")) do
      {:noreply, assign(socket, :local_error, "Only one host rewrite is allowed per step")}
    else
      changed(socket, list ++ [new_row("host")])
    end
  end

  defp add(socket, "url")
       when socket.assigns.plugin == "rewrite" and socket.assigns.side == "request" do
    list = transformations(socket.assigns)

    if Enum.any?(list, &(&1["type"] == "rewrite_url")) do
      {:noreply, assign(socket, :local_error, "Only one URL rewrite is allowed per step")}
    else
      changed(socket, list ++ [new_row("url")])
    end
  end

  defp add(socket, type) do
    side = socket.assigns.side

    if type in Enum.map(types(socket.assigns.plugin, side), &elem(&1, 1)) do
      changed(
        socket,
        transformations(socket.assigns) ++ [new_row(type)]
      )
    else
      Logger.warning(
        "TransformEditor refused to add a #{side} transformation of type #{inspect(type)}"
      )

      {:noreply, socket}
    end
  end

  defp change_row(socket, row, fun) do
    list = transformations(socket.assigns)

    case parse_row(row, list) do
      {:ok, at} -> changed(socket, List.update_at(list, at, fun))
      :error -> ignore(socket, "update", row)
    end
  end

  defp parse_row(row, list) do
    case Integer.parse(to_string(row)) do
      {at, ""} when at >= 0 and at < length(list) -> {:ok, at}
      _ -> :error
    end
  end

  defp ignore(socket, event, row) do
    Logger.warning("TransformEditor ignored #{event} of row #{inspect(row)}: no such row")
    {:noreply, socket}
  end

  # Changes one entry list of a headers or query row: `fun` takes the list's
  # input rows as shown and answers `{:ok, entries}`, or `:error` for an
  # entry that is not there. The new rows are kept as typed and the stored
  # value derived from them.
  defp edit_entries(socket, row, list, fun) do
    rows = transformations(socket.assigns)

    with {:ok, at} <- parse_row(row, rows),
         %{"type" => type} = transformation when type in @entry_types <- Enum.at(rows, at),
         {:ok, entries} <- fun.(entries_for(socket.assigns.entries, at, list, transformation)) do
      cache =
        Map.update(socket.assigns.entries, at, %{list => entries}, &Map.put(&1, list, entries))

      socket
      |> assign(:entries, cache)
      |> changed(List.update_at(rows, at, &Map.put(&1, list, derive(list, entries))))
    else
      _ -> ignore(socket, "#{list} entry change", row)
    end
  end

  defp put_entry_part({_name, value}, :name, name), do: {name, value}
  defp put_entry_part({name, _value}, :value, value), do: {name, value}
  defp put_entry_part(_name, :name, name), do: name

  # The input rows of one entry list: as typed while they still derive the
  # stored value, rebuilt from the stored value otherwise (it was changed
  # elsewhere, or the row was never typed into).
  defp entries_for(cache, at, list, transformation) do
    stored = stored_entries(transformation, list)

    case cache |> Map.get(at, %{}) |> Map.get(list) do
      entries when is_list(entries) ->
        if derive(list, entries) == stored, do: entries, else: entries_of(list, stored)

      _ ->
        entries_of(list, stored)
    end
  end

  defp stored_entries(transformation, "remove") do
    case Map.get(transformation, "remove") do
      names when is_list(names) -> names
      _ -> []
    end
  end

  defp stored_entries(transformation, list) do
    case Map.get(transformation, list) do
      map when is_map(map) -> map
      _ -> %{}
    end
  end

  defp entries_of("remove", names), do: Enum.map(names, &entry_text/1)

  defp entries_of(_list, map),
    do: Enum.map(map, fn {name, value} -> {entry_text(name), entry_text(value)} end)

  defp entry_text(text) when is_binary(text), do: text
  defp entry_text(nil), do: ""
  defp entry_text(value) when is_number(value) or is_atom(value), do: to_string(value)
  defp entry_text(value), do: inspect(value)

  # The stored value of input rows: names trimmed (never re-cased), a row
  # without a name left out, the last of two rows with one name kept.
  defp derive("remove", names) do
    names |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq()
  end

  defp derive(_list, entries) do
    entries
    |> Enum.flat_map(fn {name, value} ->
      case String.trim(name) do
        "" -> []
        trimmed -> [{trimmed, value}]
      end
    end)
    |> Map.new()
  end

  # The positions of input rows another row overrides: for `add` and
  # `modify` an earlier row whose name a later one repeats (the later value
  # is stored), for `remove` a later row repeating an earlier name.
  defp duplicate_positions("remove", names) do
    names
    |> Enum.with_index()
    |> Enum.reduce({MapSet.new(), MapSet.new()}, fn {name, at}, {seen, dups} ->
      case String.trim(name) do
        "" ->
          {seen, dups}

        trimmed ->
          if trimmed in seen,
            do: {seen, MapSet.put(dups, at)},
            else: {MapSet.put(seen, trimmed), dups}
      end
    end)
    |> elem(1)
  end

  defp duplicate_positions(_list, entries) do
    names = Enum.map(entries, fn {name, _value} -> String.trim(name) end)

    names
    |> Enum.with_index()
    |> Enum.filter(fn {name, at} -> name != "" and name in Enum.drop(names, at + 1) end)
    |> MapSet.new(fn {_name, at} -> at end)
  end

  # The pipeline editor hears of a change only when the list changed: a
  # keystroke that leaves the stored value as it was (an input row without
  # a name yet) does not re-run the preview.
  defp changed(socket, list) do
    key = list_key(socket.assigns.plugin)

    if list == transformations(socket.assigns) and
         Map.has_key?(socket.assigns.settings || %{}, key) do
      {:noreply, assign(socket, :local_error, nil)}
    else
      # The other settings (a Transform step's source and target) stay.
      settings =
        (socket.assigns.settings || %{})
        |> Map.put("direction", socket.assigns.side)
        |> Map.put(key, list)

      {:noreply, socket |> put_settings(settings) |> assign(:local_error, nil)}
    end
  end

  # The stored key of the step's list.
  defp list_key("transform"), do: "actions"
  defp list_key(_plugin), do: "rewrites"

  defp module("transform"), do: Transform
  defp module(_plugin), do: Rewrite

  # The settings errors by key: the host's, else the plugin's own while
  # the save refused the settings.
  defp keyed(%{setting_errors: [_ | _] = errors}), do: errors

  defp keyed(%{errors: [_ | _], settings: %{} = settings, plugin: plugin}),
    do: Settings.errors(module(plugin), settings)

  defp keyed(_assigns), do: []

  # Each row's first error, by its key (`RowErrors.split_keyed/6`).
  defp row_errors(keyed, assigns, count) do
    key = list_key(assigns.plugin)
    label = if key == "actions", do: "action", else: "rewrite"

    keyed
    |> RowErrors.split_keyed(assigns.errors, key, label, count)
    |> elem(0)
  end

  # The prompt of the list's picker.
  defp add_label("transform"), do: "Add action..."
  defp add_label(_plugin), do: "Add rewrite..."

  defp transformations(%{settings: settings, plugin: plugin}) when is_map(settings) do
    case Map.get(settings, list_key(plugin)) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp transformations(_settings), do: []

  defp content_type(%{"content_type" => value}) when is_binary(value), do: value
  defp content_type(_settings), do: ""

  # The target's error: its own (a URL after the body), or its To row's.
  defp target_error(errors, keyed) do
    LocationPicker.error_for(errors, "target", keyed, ["target"]) ||
      LocationPicker.error_for(errors, "target", keyed, ["targets"])
  end

  # The side whose `Content-Type` values the field suggests.
  defp content_type_side(%{"direction" => "request"}), do: :request
  defp content_type_side(_settings), do: :response

  # Whether a row is one the step's side does not take: a Rewrite on the
  # response changes headers only (`Plugins.Rewrite.types/1`). A type
  # neither side takes is left to the save's own message. Every Transform
  # action works on both sides.
  defp disallowed?("rewrite", side, %{"type" => type}),
    do: type in Rewrite.types("request") and type not in Rewrite.types(side)

  defp disallowed?(_plugin, _side, _row), do: false

  # The flag on a disallowed row and the notice over the list.
  defp disallowed_reason("response"),
    do: "Not applied on the response: a response Rewrite changes headers only."

  defp disallowed_reason(side), do: "Not applied on the #{side}."

  # The rows as rendered: a Transform step's entries carry no `type` (they
  # are all body actions), so they are shown as body rows. Only the
  # rendering sees the added `type`; what is stored never has it.
  defp display_rows("transform", rows), do: Enum.map(rows, &Map.put(&1, "type", "body"))
  defp display_rows(_plugin, rows), do: rows

  # A removed row takes its input rows with it; the rows after it move up
  # one.
  defp shift_entries(socket, removed) do
    entries =
      Map.new(Map.delete(socket.assigns.entries, removed), fn
        {at, lists} when at > removed -> {at - 1, lists}
        entry -> entry
      end)

    assign(socket, :entries, entries)
  end

  # The transformation a new row of each type starts as.
  defp new_row("protocol"), do: %{"type" => "protocol", "target_protocol" => "https"}
  defp new_row("host"), do: %{"type" => "rewrite_host", "target_host" => ""}
  defp new_row("url"), do: %{"type" => "rewrite_url", "target_url" => ""}
  defp new_row("path"), do: %{"type" => "rewrite", "new_path" => ""}
  defp new_row("query"), do: %{"type" => "query", "add" => %{}, "remove" => [], "modify" => %{}}

  defp new_row("headers"),
    do: %{"type" => "headers", "add" => %{}, "remove" => [], "modify" => %{}}

  # A Transform step's entry: the chosen body action, without a `type`,
  # with the fields it reads empty.
  defp new_row(action) do
    action |> body_action_fields() |> Map.new(&{&1, ""}) |> Map.put("action", action)
  end

  # The "Add rewrite..." / "Add action..." picker of each plugin and side: a Rewrite
  # step changes the head, a Transform step the body. A response has no
  # host, path or query of its own to rewrite.
  defp types("rewrite", "request") do
    [
      {"Protocol Rewrite", "protocol"},
      {"Host Rewrite", "host"},
      {"URL Rewrite", "url"},
      {"Header Manipulation", "headers"},
      {"Path Rewrite", "path"},
      {"Query Parameters", "query"}
    ]
  end

  defp types("rewrite", "response"), do: [{"Header Manipulation", "headers"}]

  defp types("transform", _side) do
    for {action, label, _fields} <- @body_actions,
        action not in @stored_only_actions,
        do: {label, action}
  end

  defp types(plugin, _side) do
    Logger.error("TransformEditor mounted for plugin #{inspect(plugin)}; it offers no types")
    []
  end

  defp body_action_fields(action) do
    case List.keyfind(@body_actions, action, 0) do
      {_action, _label, fields} -> fields
      nil -> ["value"]
    end
  end

  # A body action is labelled with its action's name.
  defp row_label(%{"type" => "body", "action" => action}) do
    case List.keyfind(@body_actions, action, 0) do
      {_action, label, _fields} -> label
      nil -> to_string(action || "Action")
    end
  end

  defp row_label(%{"type" => type}), do: row_label(type)
  defp row_label(%{}), do: row_label(nil)
  defp row_label("protocol"), do: "Protocol Rewrite"
  defp row_label("rewrite_host"), do: "Host Rewrite"
  defp row_label("rewrite_url"), do: "URL Rewrite"
  defp row_label("headers"), do: "Headers"
  defp row_label("rewrite"), do: "Path Rewrite"
  defp row_label("query"), do: "Query Parameters"
  defp row_label("body"), do: "Body"
  defp row_label(type), do: type || "Transformation"

  @input_class "alternera-input-sm w-full"

  @impl true
  def render(assigns) do
    side = assigns.side
    paths = Map.get(assigns.json_paths || %{}, String.to_existing_atom(side), [])

    hints = assigns.name_hints || %{}
    header_hints = Map.get(hints, String.to_existing_atom(side <> "_headers"), [])
    query_hints = if side == "request", do: Map.get(hints, :query, []), else: []

    rows = display_rows(assigns.plugin, transformations(assigns))
    keyed = keyed(assigns)

    assigns =
      assigns
      |> assign(:rows, rows)
      |> assign(:keyed, keyed)
      |> assign(:row_errors, row_errors(keyed, assigns, length(rows)))
      |> assign(:paths_json, if(paths != [], do: Jason.encode!(paths)))
      |> assign(:name_hints_by_type, %{
        "headers" => name_hint(header_hints, :ignore_case, String.to_existing_atom(side)),
        "query" => name_hint(query_hints, :exact, nil)
      })
      |> assign(:input_class, @input_class)
      |> assign(:location_hints, LocationPicker.hints(hints, assigns.json_paths || %{}))

    assigns =
      assign(
        assigns,
        :disallowed,
        assigns.rows
        |> Enum.with_index()
        |> Enum.filter(fn {row, _at} -> disallowed?(assigns.plugin, side, row) end)
        |> MapSet.new(&elem(&1, 1))
      )

    ~H"""
    <div id={@id} data-step-editor={@plugin} data-side={@side} class="space-y-4">
      <p
        :if={@local_error}
        id={"#{@prefix}-local-error"}
        class="text-xs text-red-600 dark:text-red-400"
      >
        {@local_error}
      </p>

      <div id={"#{@prefix}-list"} class="group/code">
        <StepFields.section_toggle id={"#{@prefix}-list"} editing={@editing_in}>
          Configuration
        </StepFields.section_toggle>
        <div id={"#{@prefix}-list-content"} class="mt-2 group-data-[collapsed]/code:hidden">
          <div class="flex items-center justify-end mb-2">
            <select
              id={"#{@prefix}-add-#{@side}"}
              name={"#{@prefix}-add-#{@side}"}
              phx-change="add"
              phx-target={@myself}
              aria-label={add_label(@plugin)}
              class="alternera-input-xs"
            >
              <option value="" selected>{add_label(@plugin)}</option>
              <option :for={{label, value} <- types(@plugin, @side)} value={value}>
                {label}
              </option>
            </select>
          </div>

          <LocationPicker.grid
            :if={@plugin == "transform" and @locations?}
            id={"#{@prefix}-locations"}
          >
            <LocationPicker.picker
              prefix={@prefix}
              role="source"
              label="From"
              error={LocationPicker.error_for(@errors, "source", @keyed, ["source"])}
              side={@side}
              settings={@settings || %{}}
              hints={@location_hints}
              target={@myself}
              input_class={@input_class}
              steps_before={@steps_before}
            />
            <LocationPicker.picker
              prefix={@prefix}
              role="target"
              label="To"
              error={target_error(@errors, @keyed)}
              errors={@errors}
              side={@side}
              settings={@settings || %{}}
              hints={@location_hints}
              target={@myself}
              input_class={@input_class}
            />
          </LocationPicker.grid>

          <div :if={@plugin == "transform"} class="mb-3">
            <label
              for={"#{@prefix}-content-type"}
              class="block text-xs font-medium text-gray-700 dark:text-gray-300"
            >
              Content type
            </label>
            <.suggest_input
              id={"#{@prefix}-content-type"}
              name={"#{@prefix}-content-type"}
              value={content_type(@settings)}
              suggestions={HeaderSuggestions.values(content_type_side(@settings), "Content-Type")}
              placeholder="unchanged"
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={[@input_class, "font-mono"]}
            />
            <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
              Sent with the body when the step writes it, for actions that change its format. Leave empty to keep the header as it is.
            </p>
          </div>

          <div
            :if={MapSet.size(@disallowed) > 0}
            id={"#{@prefix}-disallowed-notice"}
            role="alert"
            class="mb-2 flex items-center justify-between gap-3 p-2 bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-amber-500 rounded text-xs text-gray-700 dark:text-gray-300"
          >
            <span class="flex items-center gap-1.5">
              <.icon
                name="hero-exclamation-triangle"
                class="h-4 w-4 shrink-0 text-amber-600 dark:text-amber-400"
              />
              {disallowed_count(MapSet.size(@disallowed), @side)}
            </span>
            <button
              :if={!@read_only}
              type="button"
              id={"#{@prefix}-remove-disallowed"}
              phx-click="remove_disallowed"
              phx-target={@myself}
              class="shrink-0 px-2 py-1 text-xs font-medium rounded border border-amber-400 text-amber-800 hover:bg-amber-100 dark:border-amber-700 dark:text-amber-200 dark:hover:bg-amber-900/40"
            >
              Remove them
            </button>
          </div>

          <p :if={@rows == []} class="text-xs text-gray-500 dark:text-gray-300">None</p>

          <div class="space-y-2">
            <div
              :for={{transformation, row} <- Enum.with_index(@rows)}
              id={"#{@prefix}-#{@side}-#{row}"}
              data-disallowed={MapSet.member?(@disallowed, row)}
              class={[
                "p-2 rounded",
                if(MapSet.member?(@disallowed, row),
                  do:
                    "bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-amber-500",
                  else: "bg-gray-50 dark:bg-gray-900/40"
                )
              ]}
            >
              <div class="flex items-center justify-between mb-2">
                <span class="text-xs font-medium text-gray-700 dark:text-gray-300">
                  {row_label(transformation)}
                </span>
                <button
                  type="button"
                  id={"#{@prefix}-#{@side}-#{row}-remove"}
                  aria-label="Remove transformation"
                  phx-click="remove"
                  phx-value-row={row}
                  phx-target={@myself}
                  class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
                >
                  <.icon name="hero-trash" class="h-3 w-3" />
                </button>
              </div>

              <p
                :if={MapSet.member?(@disallowed, row)}
                id={"#{@prefix}-#{@side}-#{row}-disallowed"}
                class="mb-2 text-xs text-amber-700 dark:text-amber-300"
              >
                {disallowed_reason(@side)}
              </p>

              <p
                :if={@row_errors[row] && !MapSet.member?(@disallowed, row)}
                id={"#{@prefix}-#{@side}-#{row}-error"}
                class="mb-2 text-xs text-red-600 dark:text-red-400"
              >
                {@row_errors[row]}
              </p>

              <.row_fields
                transformation={transformation}
                side={@side}
                row={row}
                entries={@entries}
                name_hint={Map.get(@name_hints_by_type, transformation["type"])}
                paths_json={@paths_json}
                id_prefix={"#{@prefix}-#{@side}-#{row}"}
                target={@myself}
                input_class={@input_class}
              />
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp disallowed_count(1, side),
    do: "1 rewrite is not applied on the #{side}; saving refuses it."

  defp disallowed_count(count, side),
    do: "#{count} rewrites are not applied on the #{side}; saving refuses them."

  # One text field of a row: named and identified `<id_prefix>-<suffix>`,
  # reporting through `change` as it is typed.
  attr :id_prefix, :string, required: true
  attr :suffix, :string, required: true
  attr :value, :string, required: true
  attr :target, :any, required: true
  attr :class, :any, required: true
  attr :textarea, :boolean, default: false
  attr :rest, :global, include: ~w(autocomplete placeholder rows)

  defp text_field(%{textarea: true} = assigns) do
    ~H"""
    <textarea
      id={"#{@id_prefix}-#{@suffix}"}
      name={"#{@id_prefix}-#{@suffix}"}
      phx-change="change"
      phx-debounce="300"
      phx-target={@target}
      class={@class}
      {@rest}
    >{@value}</textarea>
    """
  end

  defp text_field(assigns) do
    ~H"""
    <input
      type="text"
      id={"#{@id_prefix}-#{@suffix}"}
      name={"#{@id_prefix}-#{@suffix}"}
      phx-change="change"
      phx-debounce="300"
      phx-target={@target}
      value={@value}
      class={@class}
      {@rest}
    />
    """
  end

  attr :transformation, :map, required: true
  attr :side, :string, required: true
  attr :row, :integer, required: true
  attr :entries, :map, required: true
  attr :name_hint, :map, default: nil
  attr :paths_json, :string, default: nil
  attr :id_prefix, :string, required: true
  attr :target, :any, required: true
  attr :input_class, :string, required: true

  defp row_fields(%{transformation: %{"type" => "protocol"}} = assigns) do
    ~H"""
    <div class="text-xs text-gray-600 dark:text-gray-300 mb-1">Target Protocol</div>
    <div class="flex items-center space-x-2">
      <label :for={protocol <- ["http", "https"]} class="flex items-center">
        <input
          type="radio"
          id={"#{@id_prefix}-target_protocol-#{protocol}"}
          name={"#{@id_prefix}-target_protocol"}
          value={protocol}
          checked={
            if protocol == "http",
              do: @transformation["target_protocol"] == "http",
              else: @transformation["target_protocol"] != "http"
          }
          phx-click="update"
          phx-value-row={@row}
          phx-value-field="target_protocol"
          phx-value-value={protocol}
          phx-target={@target}
          class="alternera-radio mr-1"
        />
        {String.upcase(protocol)}
      </label>
    </div>
    """
  end

  defp row_fields(%{transformation: %{"type" => "rewrite_host"}} = assigns) do
    ~H"""
    <.text_field
      id_prefix={@id_prefix}
      suffix="target_host"
      value={@transformation["target_host"] || ""}
      target={@target}
      class={@input_class}
      aria-label="Target host"
      placeholder="Target host (e.g., localhost:8089)"
    />
    """
  end

  defp row_fields(%{transformation: %{"type" => "rewrite_url"}} = assigns) do
    ~H"""
    <.text_field
      id_prefix={@id_prefix}
      suffix="target_url"
      value={@transformation["target_url"] || ""}
      target={@target}
      class={@input_class}
      aria-label="Target URL"
      placeholder="Target URL (e.g., https://staging.example.com/api/v2)"
    />
    <p id={"#{@id_prefix}-target_url-hint"} class="mt-1 text-xs text-gray-500 dark:text-gray-400">
      Sends the request to this URL: its scheme, host, port, path and query replace the
      request's, and the Host header follows.
    </p>
    """
  end

  defp row_fields(%{transformation: %{"type" => "rewrite"}} = assigns) do
    ~H"""
    <.text_field
      id_prefix={@id_prefix}
      suffix="new_path"
      value={@transformation["new_path"] || ""}
      target={@target}
      class={@input_class}
      aria-label="New path"
      placeholder="New path (e.g., /api/v2/orders)"
    />
    <p id={"#{@id_prefix}-new_path-hint"} class="mt-1 text-xs text-gray-500 dark:text-gray-400">
      Replaces the whole path with this value as written; the query string is kept.
    </p>
    """
  end

  defp row_fields(%{transformation: %{"type" => type}} = assigns)
       when type in @entry_types do
    %{transformation: transformation, entries: cache, row: row} = assigns
    noun = if type == "headers", do: "headers", else: "query parameters"

    # `set` (add, or replace one of the same name) is a headers list only
    # (`Plugins.Rewrite`); query parameters have add, modify and remove.
    labels =
      if type == "headers",
        do: [
          {"add", "Add headers"},
          {"set", "Set headers (adds the header, or replaces one of the same name)"},
          {"modify", "Modify headers (changes a header that is there; adds none)"},
          {"remove", "Remove headers"}
        ],
        else: [
          {"add", "Add #{noun}"},
          {"modify", "Modify #{noun} (replaces existing values)"},
          {"remove", "Remove #{noun}"}
        ]

    lists =
      for {list, label} <- labels do
        entries = entries_for(cache, row, list, transformation)

        %{
          list: list,
          label: label,
          entries: entries,
          duplicates: duplicate_positions(list, entries)
        }
      end

    assigns =
      assign(assigns,
        lists: lists,
        thing: if(type == "headers", do: "header", else: "parameter"),
        hint: assigns.name_hint || name_hint([], :exact, nil)
      )

    ~H"""
    <div class="space-y-3">
      <.entry_list
        :for={list <- @lists}
        list={list.list}
        label={list.label}
        entries={list.entries}
        duplicates={list.duplicates}
        thing={@thing}
        hint={@hint}
        row={@row}
        id_prefix={@id_prefix}
        target={@target}
        input_class={@input_class}
      />
    </div>
    """
  end

  # The inputs of one body action row (its label names the action): the
  # fields that action reads. The JSON field offers the source exchange's
  # JSON paths on this side, when there are any.
  defp row_fields(%{transformation: %{"type" => "body"}} = assigns) do
    action = Map.get(assigns.transformation, "action", "replace")

    assigns =
      assigns
      |> assign(:action, action)
      |> assign(:fields, body_action_fields(action))

    ~H"""
    <div class="space-y-2">
      <%!-- The JSON paths of the source exchange's body on this side (key
           names only, never values) are offered under the input. --%>
      <.suggest_input
        :if={"field" in @fields}
        id={"#{@id_prefix}-field"}
        name={"#{@id_prefix}-field"}
        value={Map.get(@transformation, "field", "")}
        suggestions={@paths_json}
        phx-change="change"
        phx-debounce="300"
        phx-target={@target}
        class={[@input_class, "font-mono"]}
        aria-label="JSON field"
        placeholder="Field (e.g., $.user.name or $.items.0.price)"
      />
      <.suggest_input
        :if={"to" in @fields}
        id={"#{@id_prefix}-to"}
        name={"#{@id_prefix}-to"}
        value={Map.get(@transformation, "to", "")}
        suggestions={@paths_json}
        phx-change="change"
        phx-debounce="300"
        phx-target={@target}
        class={[@input_class, "font-mono"]}
        aria-label="New JSON field"
        placeholder="New field (e.g., $.user.full_name)"
      />
      <.text_field
        :if={"pattern" in @fields}
        id_prefix={@id_prefix}
        suffix="pattern"
        value={Map.get(@transformation, "pattern", "")}
        target={@target}
        class={[@input_class, "font-mono"]}
        aria-label="Regex pattern"
        placeholder="Regex pattern (e.g., \bfoo\b)"
      />
      <.text_field
        :if={"replacement" in @fields}
        id_prefix={@id_prefix}
        suffix="replacement"
        value={Map.get(@transformation, "replacement", "")}
        target={@target}
        class={[@input_class, "font-mono"]}
        aria-label="Replacement"
        placeholder="Replacement (\1 refers to a group)"
      />
      <.text_field
        :if={"value" in @fields}
        textarea
        id_prefix={@id_prefix}
        suffix="value"
        value={Map.get(@transformation, "value", "")}
        target={@target}
        class={[@input_class, "font-mono"]}
        aria-label={body_value_label(@action)}
        placeholder={body_value_placeholder(@action)}
        rows="2"
      />
    </div>
    """
  end

  defp row_fields(assigns) do
    ~H"""
    <div class="text-xs text-gray-500 dark:text-gray-300">
      This transformation type has no fields here; it can be changed through the API or an import.
    </div>
    """
  end

  # The names a headers or query row offers and the recorded value of each:
  # `suggestions` the names as the hook reads them (nil without any), and
  # `values` the masked value by name (header names are matched ignoring
  # case, query parameter names exactly; only the lookup key is folded).
  # A headers row of `side` offers the recorded names, then the common
  # ones (`HeaderSuggestions`), and the typical values of the header a
  # value's row names (`value_suggestions/2`); a query row, the recorded
  # names only.
  defp name_hint(entries, match, side) do
    names = Enum.map(entries, &elem(&1, 0))

    suggestions =
      cond do
        side != nil -> HeaderSuggestions.names_json(side, names)
        names != [] -> Jason.encode!(names)
        true -> nil
      end

    %{
      suggestions: suggestions,
      values: Map.new(entries, fn {name, value} -> {hint_key(name, match), value} end),
      match: match,
      side: side
    }
  end

  defp value_suggestions(%{side: nil}, _name), do: nil
  defp value_suggestions(%{side: side}, name), do: HeaderSuggestions.values(side, name)

  defp hint_key(name, :ignore_case), do: String.downcase(name)
  defp hint_key(name, :exact), do: name

  defp recorded_value(%{values: values, match: match}, name) do
    case String.trim(name) do
      "" -> nil
      trimmed -> Map.get(values, hint_key(trimmed, match))
    end
  end

  # One entry list of a headers or query row: an input row per entry (a
  # name, a value unless it is `remove`, a bin) and an Add button. Every
  # id is `<id_prefix>-<list>-<entry>-…`. A name offers the source
  # exchange's names (`<.suggest_input>`), and a header's the common ones
  # too; a value whose name was recorded shows the recorded value, masked,
  # as its placeholder, and a header's value offers the typical values of
  # its name.
  attr :list, :string, required: true
  attr :label, :string, required: true
  attr :entries, :list, required: true
  attr :duplicates, :any, required: true
  attr :thing, :string, required: true
  attr :hint, :map, required: true
  attr :row, :integer, required: true
  attr :id_prefix, :string, required: true
  attr :target, :any, required: true
  attr :input_class, :string, required: true

  defp entry_list(assigns) do
    assigns = assign(assigns, :list_prefix, "#{assigns.id_prefix}-#{assigns.list}")

    ~H"""
    <div id={"#{@list_prefix}-entries"}>
      <div class="text-xs text-gray-600 dark:text-gray-300 mb-1">{@label}</div>
      <div class="space-y-1">
        <div :for={{entry, at} <- Enum.with_index(@entries)} id={"#{@list_prefix}-#{at}"}>
          <div class="flex items-center gap-2">
            <.suggest_input
              id={"#{@list_prefix}-#{at}-name"}
              name={"#{@list_prefix}-#{at}-name"}
              value={entry_name(entry)}
              suggestions={@hint.suggestions}
              phx-change="change"
              phx-debounce="300"
              phx-target={@target}
              class={[@input_class, "font-mono"]}
              wrapper_class="flex-1 min-w-0"
              aria-label={"#{String.capitalize(@thing)} name"}
              placeholder={"#{String.capitalize(@thing)} name"}
            />
            <.suggest_input
              :if={@list != "remove"}
              id={"#{@list_prefix}-#{at}-value"}
              name={"#{@list_prefix}-#{at}-value"}
              value={elem(entry, 1)}
              suggestions={value_suggestions(@hint, elem(entry, 0))}
              phx-change="change"
              phx-debounce="300"
              phx-target={@target}
              class={[@input_class, "font-mono"]}
              wrapper_class="flex-1 min-w-0"
              aria-label="Value"
              placeholder={recorded_value(@hint, elem(entry, 0)) || "Value"}
            />
            <button
              type="button"
              id={"#{@list_prefix}-#{at}-remove"}
              aria-label={"Remove #{@thing}"}
              phx-click="entry_remove"
              phx-value-row={@row}
              phx-value-list={@list}
              phx-value-entry={at}
              phx-target={@target}
              class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
            >
              <.icon name="hero-trash" class="h-3 w-3" />
            </button>
          </div>
          <p
            :if={MapSet.member?(@duplicates, at)}
            id={"#{@list_prefix}-#{at}-duplicate"}
            class="mt-0.5 text-xs text-amber-700 dark:text-amber-300"
          >
            {if @list == "remove",
              do: "Already listed above.",
              else: "A later row has the same name; its value is the one used."}
          </p>
        </div>
      </div>
      <button
        type="button"
        id={"#{@list_prefix}-new"}
        phx-click="entry_add"
        phx-value-row={@row}
        phx-value-list={@list}
        phx-target={@target}
        aria-label={"Add #{@thing}"}
        class="mt-1 inline-flex items-center gap-1 text-xs text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300"
      >
        <.icon name="hero-plus" class="h-3 w-3" /> Add
      </button>
    </div>
    """
  end

  defp entry_name({name, _value}), do: name
  defp entry_name(name), do: name

  defp body_value_label("replace"), do: "New body"
  defp body_value_label("append"), do: "Text to append"
  defp body_value_label("prepend"), do: "Text to prepend"
  defp body_value_label("json_set"), do: "JSON value"
  defp body_value_label("json_merge"), do: "JSON object to merge"
  defp body_value_label(_action), do: "Value"

  defp body_value_placeholder("json_set"),
    do: ~s(JSON value, e.g. "Ada", 42 or {"a": 1}; text that is not JSON is set as a string)

  defp body_value_placeholder("json_merge"), do: ~s(JSON object, e.g. {"debug": true})
  defp body_value_placeholder("replace"), do: "The new body"
  defp body_value_placeholder(_action), do: "Text"
end
