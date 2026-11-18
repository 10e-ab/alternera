defmodule AlterneraProxy.Plugins.Map.Editor do
  @moduledoc """
  Editor for a Map step's settings (`AlterneraProxy.Plugins.Map`), mounted by
  the pipeline editor once per step. The direction is not a field: the
  section the step sits in gives it (the pipeline editor hands it in and
  drops it again). Then the `each` path (blank
  leaves the key out and maps the root object; `$` says the root is the
  array), the output (only with `each`), what a missing source gives, and
  the field rows.

  A field row is a `to`, a source and, for a `from` row, a `default`. The
  row's mode select says whether its source is a `from` path or a `value`
  (JSON literal text); switching it carries the text over and drops the
  default from a value row. The mode is the stored row itself: a row with a
  `value` key and no `from` is a value row, so a value row whose text is
  still blank keeps `"value" => ""`, which `Plugins.Map.Settings` counts as
  absent. Rows are added, removed and moved up or down; "Paste rows" appends
  one `from` row per `to = from` line, trimmed, blank lines skipped and the
  others without an `=` reported.

  Of the props (`AlterneraProxy.Plugin.Editor`) it reads `id`, `prefix`, which
  every DOM id and input name here starts with, `settings`, `read_only`,
  `json_paths` (Each suggests the body's arrays and a From the paths inside
  one element, `Map.PathSuggestions`) and, through the notify, `node_key` and `notify`. Every field reports through its
  own `phx-change` (`change`, text debounced 300 ms) inside the pipeline
  editor's form, whose payload names the changed input in `_target`. Text is
  stored as typed; the new settings go to the pipeline editor with
  `AlterneraProxy.Plugin.Editor.notify_step_settings_changed/2`, string keys
  only, never a blank `each` or `default`, and only the keys the plugin reads.
  """
  use Phoenix.LiveComponent
  require Logger

  import AlterneraProxy.Plugin.Editor, only: [icon: 1, notify_step_settings_changed: 2]
  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Plugin.Editor.ByMatch
  alias AlterneraProxy.Plugins.Map, as: MapPlugin
  alias AlterneraProxy.Plugins.Map.PathSuggestions
  alias AlterneraProxy.Plugins.Map.Settings

  @setting_keys ~w(direction each output missing fields)
  @field_keys ~w(to from value default)
  @row_parts ~w(to source mode default)

  # The stored choices as a From Configuration label words them.
  @missing_labels %{"null" => "keep as null", "omit" => "leave out"}
  @output_labels %{"array" => "the mapped array", "in_place" => "in place"}

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_new(:errors, fn -> [] end)
      |> assign_new(:configured, fn -> %{} end)
      |> assign_new(:read_only, fn -> false end)
      |> assign_new(:paste_text, fn -> "" end)
      |> assign_new(:paste_note, fn -> nil end)
      |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])

    {:ok, socket}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "MapEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  # A field's change. The payload carries the whole pipeline form;
  # `_target` names the input that changed.
  def handle_event("change", params, socket) do
    with {:ok, name} <- changed_input(params, socket.assigns.prefix),
         {:ok, input} <- parse_input_name(name, socket.assigns.prefix),
         value when is_binary(value) <- Map.get(params, name) do
      typed(socket, input, value)
    else
      _ ->
        Logger.warning("MapEditor ignored a field change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  def handle_event("add_field", _params, socket) do
    changed(socket, fields(socket.assigns.settings) ++ [%{"to" => "", "from" => ""}])
  end

  def handle_event("remove_field", %{"row" => row}, socket) do
    rows = fields(socket.assigns.settings)

    case parse_row(row, rows) do
      {:ok, at} -> changed(socket, List.delete_at(rows, at))
      :error -> ignore(socket, "remove_field", row)
    end
  end

  def handle_event("move_field", %{"row" => row, "direction" => direction}, socket)
      when direction in ["up", "down"] do
    rows = fields(socket.assigns.settings)
    to = fn at -> if direction == "up", do: at - 1, else: at + 1 end

    with {:ok, at} <- parse_row(row, rows),
         true <- to.(at) in 0..(length(rows) - 1)//1 do
      field = Enum.at(rows, at)
      changed(socket, rows |> List.delete_at(at) |> List.insert_at(to.(at), field))
    else
      _ -> ignore(socket, "move_field #{direction}", row)
    end
  end

  # "Paste rows": one `to = from` row per line, appended.
  def handle_event("paste", _params, socket) do
    {rows, ignored} = parse_paste(socket.assigns.paste_text)

    note =
      case ignored do
        [] -> nil
        lines -> "Ignored line(s) without a to = from: #{Enum.join(lines, ", ")}"
      end

    if ignored != [] do
      Logger.warning("MapEditor ignored pasted line(s) #{inspect(ignored)}: no to = from")
    end

    socket = assign(socket, paste_text: "", paste_note: note)

    if rows == [],
      do: {:noreply, socket},
      else: changed(socket, fields(socket.assigns.settings) ++ rows)
  end

  def handle_event(event, params, socket) do
    Logger.warning("MapEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # The input a change event is about: `_target`, or, without one, the only
  # input of this step among the params.
  defp changed_input(%{"_target" => [name]} = params, _prefix) when is_map_key(params, name),
    do: {:ok, name}

  defp changed_input(params, prefix) do
    case Enum.filter(Map.keys(params), &match?({:ok, _}, parse_input_name(&1, prefix))) do
      [name] -> {:ok, name}
      _ -> :error
    end
  end

  # `<prefix>-<setting>` or `<prefix>-field-<row>-<part>`.
  defp parse_input_name(name, prefix) when is_binary(name) do
    case String.split(name, prefix <> "-", parts: 2) do
      ["", setting] when setting in ~w(each output missing paste) ->
        {:ok, setting}

      ["", "field-" <> rest] ->
        case String.split(rest, "-", parts: 2) do
          [row, part] when part in @row_parts -> {:ok, {:field, row, part}}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp parse_input_name(_name, _prefix), do: :error

  defp typed(socket, "paste", value),
    do: {:noreply, assign(socket, paste_text: value, paste_note: nil)}

  defp typed(socket, "each", value) do
    settings =
      if String.trim(value) == "",
        do: socket.assigns.settings |> settings() |> Map.drop(["each", "output"]),
        else: Map.put(settings(socket.assigns.settings), "each", value)

    put_settings(socket, settings)
  end

  # From Configuration (`Editor.ByMatch`): the key left out.
  defp typed(socket, setting, "") when setting in ~w(output missing),
    do: put_settings(socket, Map.delete(settings(socket.assigns.settings), setting))

  defp typed(socket, setting, value) when setting in ~w(output missing) do
    if value in choices(setting) do
      put_settings(socket, Map.put(settings(socket.assigns.settings), setting, value))
    else
      Logger.warning("MapEditor ignored #{setting} #{inspect(value)}: not one of its choices")
      {:noreply, socket}
    end
  end

  defp typed(socket, {:field, row, part}, value) do
    rows = fields(socket.assigns.settings)

    case parse_row(row, rows) do
      {:ok, at} -> changed(socket, List.update_at(rows, at, &put_part(&1, part, value)))
      :error -> ignore(socket, "#{part} change", row)
    end
  end

  # A choice left out shows as From Configuration while a Configuration step
  # may set it, else as the plugin's default.
  defp choice_default(key, default),
    do: if(ByMatch.configurable?(MapPlugin, key), do: "", else: default)

  defp choices("output"), do: Settings.outputs()
  defp choices("missing"), do: Settings.missing_modes()

  defp put_part(field, "to", value), do: Map.put(field, "to", value)

  defp put_part(field, "source", value) do
    if mode(field) == "value",
      do: Map.put(field, "value", value),
      else: Map.put(field, "from", value)
  end

  defp put_part(field, "default", value) do
    if String.trim(value) == "",
      do: Map.delete(field, "default"),
      else: Map.put(field, "default", value)
  end

  # The text goes with the row to its new mode; a value row has no default.
  defp put_part(field, "mode", "value") do
    field
    |> Map.drop(["from", "default"])
    |> Map.put("value", source_text(field))
  end

  defp put_part(field, "mode", "from") do
    field
    |> Map.delete("value")
    |> Map.put("from", source_text(field))
  end

  defp put_part(field, "mode", other) do
    Logger.warning("MapEditor ignored a row mode of #{inspect(other)}")
    field
  end

  # A row is a value row when it has a `value` and no `from` to speak of.
  defp mode(field) do
    cond do
      text(field["from"]) != "" -> "from"
      Map.has_key?(field, "value") -> "value"
      true -> "from"
    end
  end

  defp source_text(field) do
    if mode(field) == "value", do: text(field["value"]), else: text(field["from"])
  end

  defp text(value) when is_binary(value), do: value
  defp text(nil), do: ""
  defp text(value), do: Jason.encode!(value)

  # Lines `to = from`, trimmed, a blank line skipped. Answers the rows and
  # the 1-based numbers of the lines that are not a mapping.
  defp parse_paste(text) do
    text
    |> String.split(["\r\n", "\n"])
    |> Enum.with_index(1)
    |> Enum.reduce({[], []}, fn {line, number}, {rows, ignored} ->
      with false <- String.trim(line) == "",
           [to, from] <- String.split(line, "=", parts: 2),
           {to, from} when to != "" and from != "" <- {String.trim(to), String.trim(from)} do
        {[%{"to" => to, "from" => from} | rows], ignored}
      else
        true -> {rows, ignored}
        _ -> {rows, [number | ignored]}
      end
    end)
    |> then(fn {rows, ignored} -> {Enum.reverse(rows), Enum.reverse(ignored)} end)
  end

  defp parse_row(row, list) do
    case Integer.parse(to_string(row)) do
      {at, ""} when at >= 0 and at < length(list) -> {:ok, at}
      _ -> :error
    end
  end

  defp ignore(socket, event, row) do
    Logger.warning("MapEditor ignored #{event} of row #{inspect(row)}: no such row")
    {:noreply, socket}
  end

  defp changed(socket, rows),
    do: put_settings(socket, Map.put(settings(socket.assigns.settings), "fields", rows))

  # The pipeline editor hears of a change only when the settings changed.
  defp put_settings(socket, settings) do
    settings = clean(settings)

    if settings == socket.assigns.settings do
      {:noreply, socket}
    else
      notify_step_settings_changed(socket.assigns, settings)
      {:noreply, assign(socket, :settings, settings)}
    end
  end

  # Only the keys the plugin reads, string keys, a direction always.
  defp settings(settings) when is_map(settings) do
    settings
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.put_new("direction", "request")
  end

  defp settings(_settings), do: %{"direction" => "request"}

  defp clean(settings) do
    settings
    |> Map.take(@setting_keys)
    |> Map.put("fields", Enum.map(fields(settings), &Map.take(&1, @field_keys)))
  end

  defp fields(settings) when is_map(settings) do
    case Map.get(settings, "fields") || Map.get(settings, :fields) do
      list when is_list(list) ->
        Enum.map(list, fn
          %{} = field -> Map.new(field, fn {key, value} -> {to_string(key), value} end)
          other -> %{"to" => text(other)}
        end)

      _ ->
        []
    end
  end

  defp fields(_settings), do: []

  @input_class "alternera-input-sm w-full"
  @select_class "alternera-input-xs"

  # The JSON paths of the body on the step's side (`json_paths`, of the
  # exchange the editor previews), which Each and a From suggest.
  defp body_paths(assigns, %{"direction" => "response"}),
    do: assigns |> Map.get(:json_paths, %{}) |> Kernel.||(%{}) |> Map.get(:response, [])

  defp body_paths(assigns, _request),
    do: assigns |> Map.get(:json_paths, %{}) |> Kernel.||(%{}) |> Map.get(:request, [])

  @impl true
  def render(assigns) do
    # The From Configuration fields' context (`ByMatch.context/3`).
    assigns =
      assign(
        assigns,
        :by_match,
        ByMatch.context(MapPlugin, assigns[:configured], assigns[:settings])
      )

    settings = settings(assigns.settings)
    each = Map.get(settings, "each")
    paths = body_paths(assigns, settings)
    field_paths = PathSuggestions.fields(paths, if(is_binary(each), do: each))

    assigns =
      assign(assigns,
        array_paths: PathSuggestions.arrays(paths),
        field_paths: if(field_paths != [], do: Jason.encode!(field_paths)),
        each: if(is_binary(each), do: each, else: ""),
        each?: is_binary(each) and String.trim(each) != "",
        output: Map.get(settings, "output", choice_default("output", "array")),
        missing: Map.get(settings, "missing", choice_default("missing", "null")),
        missing_from:
          ByMatch.choice_label(assigns.by_match, "missing", "keep as null", nil,
            labels: @missing_labels
          ),
        missing_title:
          ByMatch.title(assigns.by_match, "missing",
            default: "keep as null",
            labels: @missing_labels
          ),
        output_from:
          ByMatch.choice_label(assigns.by_match, "output", "the mapped array", nil,
            labels: @output_labels
          ),
        output_title:
          ByMatch.title(assigns.by_match, "output",
            default: "the mapped array",
            labels: @output_labels
          ),
        rows: fields(settings),
        input_class: @input_class,
        select_class: @select_class
      )

    assigns = assign(assigns, :last, length(assigns.rows) - 1)

    ~H"""
    <div id={@id} data-step-editor="map" class="space-y-4">
      <p class="text-xs text-gray-500 dark:text-gray-300">
        Map the JSON body to a new shape, one output field per row: copy it from a path in the input or set it to a fixed JSON value.
      </p>

      <div class="grid grid-cols-1 sm:grid-cols-2 gap-3">
        <div>
          <label
            for={"#{@prefix}-missing"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Missing source
          </label>
          <select
            id={"#{@prefix}-missing"}
            name={"#{@prefix}-missing"}
            phx-change="change"
            phx-target={@myself}
            class={["w-full", @select_class]}
            title={@missing_title}
          >
            <option :if={@missing_from} value="" selected={@missing == ""}>{@missing_from}</option>
            <option value="null" selected={@missing == "null"}>Keep the field as null</option>
            <option value="omit" selected={@missing == "omit"}>Leave the field out</option>
          </select>
        </div>

        <div>
          <label
            for={"#{@prefix}-each"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Each (array path)
          </label>
          <.suggest_input
            id={"#{@prefix}-each"}
            name={"#{@prefix}-each"}
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            value={@each}
            suggestions={@array_paths}
            {ByMatch.field(@by_match, "each", example: "resultSet1", fallback: "e.g. resultSet1, or $ for a root array")}
            class={[@input_class, "font-mono"]}
          />
          <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            Blank maps the root object. A path maps every element of the array there; $ means the body itself is the array.
          </p>
        </div>

        <div :if={@each?}>
          <label
            for={"#{@prefix}-output"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Output
          </label>
          <select
            id={"#{@prefix}-output"}
            name={"#{@prefix}-output"}
            phx-change="change"
            phx-target={@myself}
            class={["w-full", @select_class]}
            title={@output_title}
          >
            <option :if={@output_from} value="" selected={@output == ""}>{@output_from}</option>
            <option value="array" selected={@output == "array"}>
              The mapped array becomes the body
            </option>
            <option value="in_place" selected={@output == "in_place"}>
              Replace the array in place
            </option>
          </select>
        </div>
      </div>

      <div>
        <div class="flex items-center justify-between mb-2">
          <h5 class="text-xs font-medium text-gray-700 dark:text-gray-300">Fields</h5>
          <button
            type="button"
            id={"#{@prefix}-field-add"}
            phx-click="add_field"
            phx-target={@myself}
            class="inline-flex items-center gap-1 text-xs text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300"
          >
            <.icon name="hero-plus" class="h-3 w-3" /> Add field
          </button>
        </div>

        <p
          :if={@rows == []}
          id={"#{@prefix}-fields-empty"}
          class="text-xs text-gray-500 dark:text-gray-300"
        >
          None
        </p>

        <div
          :if={@rows != []}
          class="hidden sm:grid grid-cols-[1fr_5.5rem_1fr_1fr_4.5rem] gap-2 mb-1 text-xs text-gray-600 dark:text-gray-300"
        >
          <span>To</span>
          <span>Source</span>
          <span>From path or JSON value</span>
          <span>Default</span>
          <span></span>
        </div>

        <div class="space-y-2">
          <div
            :for={{field, row} <- Enum.with_index(@rows)}
            id={"#{@prefix}-field-#{row}"}
            data-field-mode={mode(field)}
            class="grid grid-cols-1 sm:grid-cols-[1fr_5.5rem_1fr_1fr_4.5rem] gap-2 items-center p-2 sm:p-0 bg-gray-50 sm:bg-transparent dark:bg-gray-900/40 sm:dark:bg-transparent rounded"
          >
            <%!-- A field often keeps its source name, so To offers the
                 source paths too. --%>
            <.suggest_input
              id={"#{@prefix}-field-#{row}-to"}
              name={"#{@prefix}-field-#{row}-to"}
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              value={text(field["to"])}
              suggestions={@field_paths}
              aria-label={"Field #{row + 1} to"}
              placeholder="to (e.g. price.list)"
              class={[@input_class, "font-mono"]}
            />
            <select
              id={"#{@prefix}-field-#{row}-mode"}
              name={"#{@prefix}-field-#{row}-mode"}
              phx-change="change"
              phx-target={@myself}
              aria-label={"Field #{row + 1} source"}
              class={["w-full", @select_class]}
            >
              <option value="from" selected={mode(field) == "from"}>from</option>
              <option value="value" selected={mode(field) == "value"}>value</option>
            </select>
            <.suggest_input
              id={"#{@prefix}-field-#{row}-source"}
              name={"#{@prefix}-field-#{row}-source"}
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              value={source_text(field)}
              suggestions={if(mode(field) == "from", do: @field_paths)}
              aria-label={
                if mode(field) == "value",
                  do: "Field #{row + 1} JSON value",
                  else: "Field #{row + 1} from path"
              }
              placeholder={
                if mode(field) == "value",
                  do: ~s(JSON, e.g. "erp" or 42),
                  else: "path (e.g. CompanyCode)"
              }
              class={[@input_class, "font-mono"]}
            />
            <div>
              <input
                :if={mode(field) == "from"}
                type="text"
                id={"#{@prefix}-field-#{row}-default"}
                name={"#{@prefix}-field-#{row}-default"}
                phx-change="change"
                phx-debounce="300"
                phx-target={@myself}
                value={text(field["default"])}
                autocomplete="off"
                aria-label={"Field #{row + 1} default"}
                placeholder="default (JSON, optional)"
                class={[@input_class, "font-mono"]}
              />
            </div>
            <div class="flex items-center justify-end gap-1">
              <button
                type="button"
                id={"#{@prefix}-field-#{row}-move-up"}
                phx-click="move_field"
                phx-value-row={row}
                phx-value-direction="up"
                phx-target={@myself}
                disabled={row == 0}
                aria-label={"Move field #{row + 1} up"}
                class="p-1 text-gray-600 hover:text-gray-900 disabled:opacity-30 dark:text-gray-300 dark:hover:text-white"
              >
                <.icon name="hero-arrow-up" class="h-3 w-3" />
              </button>
              <button
                type="button"
                id={"#{@prefix}-field-#{row}-move-down"}
                phx-click="move_field"
                phx-value-row={row}
                phx-value-direction="down"
                phx-target={@myself}
                disabled={row == @last}
                aria-label={"Move field #{row + 1} down"}
                class="p-1 text-gray-600 hover:text-gray-900 disabled:opacity-30 dark:text-gray-300 dark:hover:text-white"
              >
                <.icon name="hero-arrow-down" class="h-3 w-3" />
              </button>
              <button
                type="button"
                id={"#{@prefix}-field-#{row}-remove"}
                phx-click="remove_field"
                phx-value-row={row}
                phx-target={@myself}
                aria-label={"Remove field #{row + 1}"}
                class="p-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
              >
                <.icon name="hero-trash" class="h-3 w-3" />
              </button>
            </div>
          </div>
        </div>
      </div>

      <details id={"#{@prefix}-paste-panel"} class="text-xs" phx-hook=".PasteFocus">
        <%!-- A colocated hook (`AlterneraProxy.Plugin.Editor`, "JS hooks and
        CSS"): the package's JS lives with its editor and reaches the bundle
        through `mix alternera.plugin_assets`. Opening the panel puts the
        cursor in the textarea, and the panel stays open across a patch:
        the server never renders `open`, so a re-render (the editing
        presence the focus itself reports, the first keystroke's change)
        would otherwise close it and drop the cursor. --%>
        <script :type={Phoenix.LiveView.ColocatedHook} name=".PasteFocus">
          export default {
            mounted() {
              this.open = this.el.open;
              this.el.addEventListener("toggle", () => {
                this.open = this.el.open;
                if (this.el.open && !this.restoring) this.el.querySelector("textarea")?.focus();
                this.restoring = false;
              });
            },
            beforeUpdate() {
              this.hadFocus = this.el.contains(document.activeElement);
            },
            updated() {
              if (this.open && !this.el.open) {
                this.restoring = true;
                this.el.open = true;
                if (this.hadFocus) this.el.querySelector("textarea")?.focus();
              }
            }
          };
        </script>
        <summary class="cursor-pointer text-gray-700 dark:text-gray-300">Paste rows</summary>
        <div class="mt-2 space-y-2">
          <textarea
            id={"#{@prefix}-paste"}
            name={"#{@prefix}-paste"}
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            rows="4"
            aria-label="Rows to paste"
            placeholder="One mapping per line, to = from:\ncompany_code = CompanyCode\nprice.list = ItemListPrice"
            class={[@input_class, "font-mono"]}
          >{@paste_text}</textarea>
          <button
            type="button"
            id={"#{@prefix}-paste-apply"}
            phx-click="paste"
            phx-target={@myself}
            class="alternera-btn alternera-btn-primary alternera-btn-sm"
          >
            Append rows
          </button>
          <p
            :if={@paste_note}
            id={"#{@prefix}-paste-note"}
            class="text-xs text-amber-700 dark:text-amber-300"
          >
            {@paste_note}
          </p>
        </div>
      </details>
    </div>
    """
  end
end
