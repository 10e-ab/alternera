defmodule Alternera.Plugins.Set.Editor do
  @moduledoc """
  Editor for a Set step's settings (`Alternera.Plugins.Set`), mounted by
  the pipeline editor once per step. The direction is not a field: the
  section the step sits in gives it (the pipeline editor hands it in and
  drops it again).

  A row is two lines. The first is **To**, a `LocationPicker`. The second is
  the row's mode select, **From**, **Text** (a template) or **JSON**, and then
  a `LocationPicker` or a value field; a From row has an optional **If
  missing** default under it. A Text value and If missing are templates
  and suggest the `${…}` references (`TemplateSuggestions.for_step/1`).
  Rows are added, removed and moved up or down,
  and run in the order shown.

  A row's mode is the stored row itself: with a `from` it is a From row, and
  a `value` that is not text is a JSON one. Text and JSON hold the same key,
  so the JSON a user is typing is kept apart from the settings, in `:ui`
  (`%{row => %{as, draft, error}}`): JSON that does not parse stays there as
  a draft with the problem under the field, and the row keeps its last valid
  value, as in `StoreEditor`. JSON null is refused the same way, since the
  plugin has it as no value. The drafts follow their rows when rows move,
  and go when the rows change anywhere else (a version restore).

  A location is always explicit in a row, whole body included. A new row is
  Text, writing a header of the step's side: a whole body as the default
  would put every row of the step in the body phase.

  Of the props (`Alternera.Plugin.Editor`) it reads `id`, `prefix`, which
  every DOM id and input name here starts with (`<prefix>-value-<row>…`, rows
  from 0), `settings`, `errors`, `read_only`, `json_paths`, `name_hints`,
  `steps_before`, `setting_errors` and, through the notify, `node_key` and
  `notify`. Fields report through `change` (`_target` naming the field), the
  pickers through `location`; it is on the editor base (`use
  Alternera.Plugin.Editor`), which refuses every event while read only and
  logs one it does not take. A save error about a row shows at its row,
  under the picker its key names (`["values", row, "to"]` at To,
  `"from"` at From), from the host's `setting_errors`, else the plugin's own
  (`Alternera.Plugin.Settings.errors/2`) while the save refused the
  settings; a refusal the settings pass (a check of the whole pipeline)
  shows at its row by its words (`Set value N: …`, `RowErrors.split/4`).
  `LocationPicker.role_of_error/1` keeps them out of the step's error box.
  """
  use Alternera.Plugin.Editor

  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias Alternera.Plugin.Editor.LocationPicker
  alias Alternera.Plugin.Editor.RowErrors
  alias Alternera.Plugin.Editor.TargetList
  alias Alternera.Plugin.Editor.TemplateSuggestions
  alias Alternera.Plugin.SettingError
  alias Alternera.Plugin.Settings
  alias Alternera.Plugins.Set

  @modes [{"From", "from"}, {"Text", "text"}, {"JSON", "json"}]
  @row_keys ~w(to from value default)
  @row_parts ~w(mode text default)

  @input_class "alternera-input-sm w-full"
  @select_class "alternera-input-xs"

  @impl true
  def update(assigns, socket) do
    ui = if changed_elsewhere?(assigns, socket), do: %{}, else: socket.assigns[:ui] || %{}

    {:ok,
     socket
     |> update_props(assigns)
     |> assign(:ui, ui)
     |> assign_new(:json_paths, fn -> %{} end)
     |> assign_new(:name_hints, fn -> %{} end)
     |> assign_new(:steps_before, fn -> [] end)}
  end

  defp changed_elsewhere?(%{settings: incoming}, %{assigns: %{settings: settings}}),
    do: rows(incoming) != rows(settings)

  defp changed_elsewhere?(_assigns, _socket), do: false

  @impl true
  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    rows = rows(socket.assigns.settings)

    with {:ok, row, part} <- parse_input_name(name, socket.assigns.prefix),
         {:ok, at} <- parse_row(row, rows),
         value when is_binary(value) <- Map.fetch!(params, name) do
      typed(socket, rows, at, part, value)
    else
      _ ->
        Logger.warning("SetEditor ignored a change of #{name}")
        {:noreply, socket}
    end
  end

  def handle_event("change", params, socket) do
    Logger.warning("SetEditor ignored a change of #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # A row's To or From: the kind select or the name/path field. The picker
  # leaves out a location that is the side's whole body; a row keeps it.
  def handle_event("location", %{"_target" => [name]} = params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    rows = rows(raw)
    side = side(settings(raw))

    with {:ok, row, "loc-" <> _part} <- parse_input_name(name, prefix),
         {:ok, at} <- parse_row(row, rows),
         current = Enum.at(rows, at),
         {:ok, picked} <-
           LocationPicker.changed(params, "#{prefix}-value-#{at}", locations(current), side) do
      put_row(socket, rows, at, placed(current, picked, side), Map.get(socket.assigns.ui, at))
    else
      _ ->
        Logger.warning("SetEditor ignored a location change of #{name}")
        {:noreply, socket}
    end
  end

  def handle_event("location", params, socket) do
    Logger.warning("SetEditor ignored a location change: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  def handle_event("add_value", _params, socket) do
    settings = settings(socket.assigns.settings)
    report(socket, Map.put(settings, "values", settings["values"] ++ [new_row(settings)]))
  end

  def handle_event("remove_value", %{"row" => row}, socket) do
    rows = rows(socket.assigns.settings)

    case parse_row(row, rows) do
      {:ok, at} -> reordered(socket, rows, rows |> order() |> List.delete_at(at))
      :error -> ignore(socket, "remove_value", row)
    end
  end

  def handle_event("move_value", %{"row" => row, "direction" => direction}, socket)
      when direction in ["up", "down"] do
    rows = rows(socket.assigns.settings)
    to = fn at -> if direction == "up", do: at - 1, else: at + 1 end

    with {:ok, at} <- parse_row(row, rows),
         true <- to.(at) in 0..(length(rows) - 1)//1 do
      reordered(
        socket,
        rows,
        rows |> order() |> List.delete_at(at) |> List.insert_at(to.(at), at)
      )
    else
      _ -> ignore(socket, "move_value #{direction}", row)
    end
  end

  # `<prefix>-value-<row>-<part>`, a picker's part starting with `loc-`.
  defp parse_input_name(name, prefix) do
    with ["", rest] <- String.split(name, prefix <> "-value-", parts: 2),
         [row, part] <- String.split(rest, "-", parts: 2),
         true <- part in @row_parts or String.starts_with?(part, "loc-") do
      {:ok, row, part}
    else
      _ -> :error
    end
  end

  defp parse_row(row, list) do
    case Integer.parse(to_string(row)) do
      {at, ""} when at >= 0 and at < length(list) -> {:ok, at}
      _ -> :error
    end
  end

  defp ignore(socket, event, row) do
    Logger.warning("SetEditor ignored #{event} of row #{inspect(row)}: no such row")
    {:noreply, socket}
  end

  defp typed(socket, rows, at, "mode", mode) when mode in ~w(from text json) do
    side = side(settings(socket.assigns.settings))
    row = Enum.at(rows, at)
    {row, ui} = to_mode(mode, row, shown_text(row, "text", ui(socket, at)), side)
    put_row(socket, rows, at, row, ui)
  end

  defp typed(socket, rows, at, "text", text) do
    row = Enum.at(rows, at)

    case row_mode(row, ui(socket, at)) do
      "json" ->
        {row, ui} = json_row(row, text)
        put_row(socket, rows, at, row, ui)

      "text" ->
        put_row(socket, rows, at, Map.put(row, "value", text), ui(socket, at))

      "from" ->
        ignore(socket, "text change", at)
    end
  end

  defp typed(socket, rows, at, "default", text) do
    row = Enum.at(rows, at)

    if Map.has_key?(row, "from") do
      row =
        if String.trim(text) == "",
          do: Map.delete(row, "default"),
          else: Map.put(row, "default", text)

      put_row(socket, rows, at, row, ui(socket, at))
    else
      ignore(socket, "default change", at)
    end
  end

  defp typed(socket, _rows, at, part, value) do
    Logger.warning("SetEditor ignored #{part} #{inspect(value)} of row #{at}")
    {:noreply, socket}
  end

  defp to_mode("from", row, _text, side) do
    row =
      row
      |> Map.delete("value")
      |> Map.put_new("from", %{"in" => LocationPicker.default_body("source", side)})

    {row, nil}
  end

  defp to_mode("text", row, text, _side) do
    {row |> Map.drop(["from", "default"]) |> Map.put("value", text), %{as: "text"}}
  end

  # Text → JSON parses what is there; an empty field has nothing to parse.
  defp to_mode("json", row, text, _side) do
    row = row |> Map.drop(["from", "default"]) |> Map.put_new("value", "")

    if String.trim(text) == "",
      do: {Map.put(row, "value", ""), %{as: "json"}},
      else: json_row(row, text)
  end

  defp json_row(row, text) do
    case parse_json(text) do
      {:ok, value} -> {Map.put(row, "value", value), %{as: "json"}}
      {:error, message} -> {row, %{as: "json", draft: text, error: message}}
    end
  end

  defp parse_json(text) do
    case Jason.decode(text) do
      {:ok, nil} -> {:error, "null is no value"}
      {:ok, value} -> {:ok, value}
      {:error, %Jason.DecodeError{} = error} -> {:error, "not JSON: " <> Exception.message(error)}
    end
  end

  # The row after a picker's change: its `to`, and its `from` on a From row.
  defp placed(row, picked, side) do
    row =
      Map.put(
        row,
        "to",
        Map.get(picked, "target", %{"in" => LocationPicker.default_body("target", side)})
      )

    if Map.has_key?(row, "from") do
      Map.put(
        row,
        "from",
        Map.get(picked, "source", %{"in" => LocationPicker.default_body("source", side)})
      )
    else
      row
    end
  end

  # What the pickers read: only a location that is an object.
  defp locations(row) do
    for {role, key} <- [{"target", "to"}, {"source", "from"}],
        %{} = location <- [row[key]],
        into: %{},
        do: {role, location}
  end

  defp new_row(settings), do: %{"to" => %{"in" => headers(side(settings))}, "value" => ""}

  defp headers("response"), do: "response_headers"
  defp headers("answer"), do: "response_headers"
  defp headers(_side), do: "request_headers"

  defp order(rows), do: Enum.to_list(0..(length(rows) - 1)//1)

  # The rows in `order` (old positions, in their new order), drafts with them.
  defp reordered(socket, rows, order) do
    ui =
      for {old, new} <- Enum.with_index(order),
          state = Map.get(socket.assigns.ui, old),
          into: %{},
          do: {new, state}

    values = Enum.map(order, &Enum.at(rows, &1))

    socket
    |> assign(:ui, ui)
    |> report(socket.assigns.settings |> settings() |> Map.put("values", values))
  end

  defp put_row(socket, rows, at, row, ui) do
    ui = if ui, do: Map.put(socket.assigns.ui, at, ui), else: Map.delete(socket.assigns.ui, at)
    settings = settings(socket.assigns.settings)

    socket
    |> assign(:ui, ui)
    |> report(Map.put(settings, "values", List.replace_at(rows, at, row)))
  end

  # The pipeline editor hears of a change only when the settings changed,
  # as this editor keeps them (`settings/1`).
  defp report(socket, settings) do
    if settings == settings(socket.assigns.settings),
      do: {:noreply, socket},
      else: {:noreply, put_settings(socket, settings)}
  end

  # Only the keys the plugin reads, string keys.
  defp settings(settings) when is_map(settings) do
    settings
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.take(["direction"])
    |> Map.put("values", rows(settings))
  end

  defp settings(_settings), do: %{"values" => []}

  defp rows(%{} = settings) do
    case Map.get(settings, "values") || Map.get(settings, :values) do
      list when is_list(list) -> Enum.map(list, &row/1)
      _ -> []
    end
  end

  defp rows(_settings), do: []

  defp row(%{} = row) do
    row |> Map.new(fn {key, value} -> {to_string(key), value} end) |> Map.take(@row_keys)
  end

  defp row(_other), do: %{}

  defp side(%{"direction" => "response"}), do: "response"
  # The own Implementation steps, which read and write both messages.
  defp side(%{"direction" => "answer"}), do: "answer"
  defp side(_settings), do: "request"

  defp ui(socket, at), do: Map.get(socket.assigns.ui, at)

  defp row_mode(%{"from" => _from}, _ui), do: "from"
  defp row_mode(_row, %{as: as}), do: as

  defp row_mode(%{"value" => value}, _ui) when not is_binary(value) and not is_nil(value),
    do: "json"

  defp row_mode(_row, _ui), do: "text"

  # What the value field shows. A JSON draft as typed; text stored from JSON
  # (`"a"`) has to stay JSON there, or the next change would not parse.
  defp shown_text(_row, _mode, %{draft: draft}), do: draft
  defp shown_text(%{"value" => ""}, _mode, _ui), do: ""

  defp shown_text(%{"value" => value}, "json", _ui) when is_binary(value),
    do: Jason.encode!(value)

  defp shown_text(%{"value" => value}, _mode, _ui) when is_binary(value), do: value
  defp shown_text(%{"value" => nil}, _mode, _ui), do: ""
  defp shown_text(%{"value" => value}, _mode, _ui), do: Jason.encode!(value, pretty: true)
  defp shown_text(_row, _mode, _ui), do: ""

  defp field_text(value) when is_binary(value), do: value
  defp field_text(nil), do: ""
  defp field_text(value), do: Jason.encode!(value)

  # The step's errors by key: the host's, else the plugin's own while the
  # save refused the settings (none when they pass).
  defp keyed(%{setting_errors: [_ | _] = errors}), do: errors
  defp keyed(%{errors: [_ | _], settings: settings}), do: Settings.errors(Set, settings)
  defp keyed(_assigns), do: []

  # Each row's errors by where they show: `:target` (To), `:source` (From,
  # on a From row) or `:row`, and the row errors past the last row, which
  # show above the values. A refusal no keyed error says (a check of the
  # whole pipeline, which the settings pass) shows at its row by its words
  # (`Set value N: …`).
  defp row_errors(keyed, errors, count, modes) do
    rendered = Enum.map(keyed, &Settings.message(Set, &1))
    {by_words, rest} = RowErrors.split((errors || []) -- rendered, "Set value", count)

    {by_row, past} =
      Enum.reduce(keyed, {%{}, []}, fn %SettingError{} = error, {by_row, past} ->
        case SettingError.row(error, "values") do
          at when is_integer(at) and at < count ->
            place = place(error.key, Map.get(modes, at))
            text = RowErrors.field_text(error)
            {Map.update(by_row, at, %{place => text}, &Map.put_new(&1, place, text)), past}

          at when is_integer(at) ->
            {by_row, past ++ [Settings.message(Set, error)]}

          nil ->
            {by_row, past}
        end
      end)

    by_row =
      Enum.reduce(by_words, by_row, fn {at, text}, by_row ->
        Map.update(by_row, at, %{row: text}, &Map.put_new(&1, :row, text))
      end)

    {by_row, past ++ rest}
  end

  defp place(["values", _at, "to" | _rest], _mode), do: :target
  defp place(["values", _at, "from" | _rest], "from"), do: :source
  defp place(_key, _mode), do: :row

  @impl true
  def render(assigns) do
    settings = settings(assigns.settings)
    side = side(settings)
    rows = settings["values"]

    modes =
      rows
      |> Enum.with_index()
      |> Map.new(fn {row, at} -> {at, row_mode(row, Map.get(assigns.ui, at))} end)

    {row_errors, rest} = row_errors(keyed(assigns), assigns.errors, length(rows), modes)

    assigns =
      assign(assigns,
        side: side,
        last: length(rows) - 1,
        # A row refusal past the last row: the step's error box leaves it to
        # this editor, so it shows above the values.
        list_errors: Enum.filter(rest, &LocationPicker.role_of_error/1),
        to_kinds: TargetList.kinds(%{}, side, []),
        location_hints:
          LocationPicker.hints(assigns.name_hints || %{}, assigns.json_paths || %{}),
        template_suggestions: TemplateSuggestions.for_step(assigns),
        rows:
          rows
          |> Enum.with_index()
          |> Enum.map(fn {row, at} ->
            ui = Map.get(assigns.ui, at)
            mode = row_mode(row, ui)

            %{
              at: at,
              dom: "#{assigns.prefix}-value-#{at}",
              mode: mode,
              locations: locations(row),
              text: shown_text(row, mode, ui),
              default: field_text(row["default"]),
              parse_error: ui && Map.get(ui, :error),
              errors: Map.get(row_errors, at, %{}),
              step_errors: assigns.errors || []
            }
          end)
      )

    ~H"""
    <div id={@id} data-step-editor="set" data-side={@side} class="group/code">
      <.section_toggle id={@id}>Configuration</.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Writes each value to its place, top to bottom: a row sees what the rows above it wrote. A From row with nothing to read and no If missing fails the step: On failure decides whether the request goes on.
        </p>

        <fieldset
          id={"#{@prefix}-values"}
          disabled={@read_only}
          class="min-w-0 border-0 p-0 space-y-2"
        >
          <div class="flex items-center justify-between">
            <span class="text-xs font-medium text-gray-700 dark:text-gray-300">Values</span>
            <button
              type="button"
              id={"#{@prefix}-value-add"}
              phx-click="add_value"
              phx-target={@myself}
              class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
            >
              <.icon name="hero-plus" class="w-3 h-3" /> Add value
            </button>
          </div>

          <p
            :for={{message, at} <- Enum.with_index(@list_errors)}
            id={"#{@prefix}-values-error-#{at}"}
            role="alert"
            class="flex items-start gap-1 text-xs font-medium text-red-700 dark:text-red-300"
          >
            <.icon name="hero-exclamation-circle" class="mt-px h-3.5 w-3.5 shrink-0" />
            <span>{message}</span>
          </p>

          <p
            :if={@rows == []}
            id={"#{@prefix}-values-empty"}
            class="text-xs text-gray-500 dark:text-gray-300"
          >
            None
          </p>

          <.value_row
            :for={row <- @rows}
            row={row}
            last={@last}
            side={@side}
            to_kinds={@to_kinds}
            hints={@location_hints}
            steps_before={@steps_before}
            template_suggestions={@template_suggestions}
            target={@myself}
          />
        </fieldset>
      </div>
    </div>
    """
  end

  attr :row, :map, required: true
  attr :last, :integer, required: true
  attr :side, :string, required: true
  attr :to_kinds, :list, required: true
  attr :hints, :map, required: true
  attr :steps_before, :list, required: true
  attr :template_suggestions, :string, default: nil
  attr :target, :any, required: true

  defp value_row(assigns) do
    assigns =
      assign(assigns,
        modes: @modes,
        input_class: @input_class,
        select_class: @select_class
      )

    ~H"""
    <div
      id={@row.dom}
      data-value-mode={@row.mode}
      class={[
        "rounded border p-2 space-y-1.5",
        if(@row.errors == %{},
          do: "border-gray-200 dark:border-gray-700",
          else: "border-red-300 dark:border-red-700"
        )
      ]}
    >
      <div class="flex items-start gap-2">
        <div class="flex-1 min-w-0">
          <LocationPicker.grid id={"#{@row.dom}-to"}>
            <LocationPicker.picker
              prefix={@row.dom}
              role="target"
              label="To"
              kinds={@to_kinds}
              error={@row.errors[:target]}
              errors={@row.step_errors}
              side={@side}
              settings={@row.locations}
              hints={@hints}
              target={@target}
              input_class={@input_class}
            />
          </LocationPicker.grid>
        </div>
        <div class="flex items-center gap-0.5 shrink-0">
          <button
            type="button"
            id={"#{@row.dom}-move-up"}
            phx-click="move_value"
            phx-value-row={@row.at}
            phx-value-direction="up"
            phx-target={@target}
            disabled={@row.at == 0}
            aria-label={"Move value #{@row.at + 1} up"}
            class="alternera-icon-btn"
          >
            <.icon name="hero-arrow-up" class="h-3 w-3" />
          </button>
          <button
            type="button"
            id={"#{@row.dom}-move-down"}
            phx-click="move_value"
            phx-value-row={@row.at}
            phx-value-direction="down"
            phx-target={@target}
            disabled={@row.at == @last}
            aria-label={"Move value #{@row.at + 1} down"}
            class="alternera-icon-btn"
          >
            <.icon name="hero-arrow-down" class="h-3 w-3" />
          </button>
          <button
            type="button"
            id={"#{@row.dom}-remove"}
            phx-click="remove_value"
            phx-value-row={@row.at}
            phx-target={@target}
            aria-label={"Remove value #{@row.at + 1}"}
            class="alternera-icon-btn text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
          >
            <.icon name="hero-trash" class="h-3 w-3" />
          </button>
        </div>
      </div>

      <div class="flex items-start gap-1.5">
        <select
          id={"#{@row.dom}-mode"}
          name={"#{@row.dom}-mode"}
          phx-change="change"
          phx-target={@target}
          aria-label={"Value #{@row.at + 1} source"}
          class={[@select_class, "shrink-0"]}
        >
          <option :for={{label, mode} <- @modes} value={mode} selected={mode == @row.mode}>
            {label}
          </option>
        </select>

        <%!-- The mode select says From, so the picker's own label is for
             screen readers: `sr-only` takes it out of the grid's cells,
             which leaves the symbol, the kind and the field. --%>
        <div
          :if={@row.mode == "from"}
          id={"#{@row.dom}-from"}
          class="flex-1 min-w-0 grid grid-cols-[auto_minmax(0,max-content)_minmax(9rem,1fr)] items-center gap-x-1.5 gap-y-1.5 [&>div>span:first-child]:sr-only"
        >
          <LocationPicker.picker
            prefix={@row.dom}
            role="source"
            label="From"
            error={@row.errors[:source]}
            side={@side}
            settings={@row.locations}
            hints={@hints}
            target={@target}
            input_class={@input_class}
            steps_before={@steps_before}
          />
        </div>

        <div :if={@row.mode != "from"} class="flex-1 min-w-0">
          <.suggest_input
            type="textarea"
            id={"#{@row.dom}-text"}
            name={"#{@row.dom}-text"}
            value={@row.text}
            mode="template"
            suggestions={if(@row.mode == "text", do: @template_suggestions)}
            rows="2"
            spellcheck="false"
            phx-change="change"
            phx-debounce="400"
            phx-target={@target}
            aria-label={"Value #{@row.at + 1}"}
            aria-invalid={@row.parse_error && "true"}
            placeholder={
              if(@row.mode == "json",
                do: ~s({"seen": true}),
                else: "a template: ${input.name}, ${steps.id.body}, ${var.name}"
              )
            }
            class={[@input_class, "font-mono", @row.parse_error && "alternera-input-error"]}
          />
          <p
            :if={@row.parse_error}
            id={"#{@row.dom}-text-error"}
            class="text-xs text-red-600 dark:text-red-400"
          >
            {@row.parse_error}; the row keeps its last valid value.
          </p>
        </div>
      </div>

      <div :if={@row.mode == "from"} class="flex items-center gap-1.5">
        <label
          for={"#{@row.dom}-default"}
          class="shrink-0 text-xs font-medium text-gray-700 dark:text-gray-300"
        >
          If missing
        </label>
        <.suggest_input
          id={"#{@row.dom}-default"}
          name={"#{@row.dom}-default"}
          value={@row.default}
          mode="template"
          suggestions={@template_suggestions}
          wrapper_class="flex-1 min-w-0"
          spellcheck="false"
          phx-change="change"
          phx-debounce="300"
          phx-target={@target}
          placeholder="optional, a template; written when there is nothing to read"
          class={[@input_class, "font-mono"]}
        />
      </div>

      <p
        :if={@row.errors[:row]}
        id={"#{@row.dom}-error"}
        role="alert"
        class="flex items-start gap-1 text-xs font-medium text-red-700 dark:text-red-300"
      >
        <.icon name="hero-exclamation-circle" class="mt-px h-3.5 w-3.5 shrink-0" />
        {@row.errors[:row]}
      </p>
    </div>
    """
  end
end
