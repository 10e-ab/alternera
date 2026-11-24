defmodule AlterneraProxyWeb.PipelinesLive.Plugins.RespondEditor do
  @moduledoc """
  Editor for a Respond step's settings (`AlterneraProxy.Plugins.Respond`),
  mounted by the pipeline editor once per step: **Status** (a number, or a
  template such as `${error.status}`; blank is 200), **Headers** (name and
  value rows, values are templates), **Body** (**Text**, a template, or
  **From** a place of the exchange, `Plugin.Location`, picked with the
  `LocationPicker` the Store and Transform steps use, so a step output is
  offered with the rest) and **Content type**.

  The Body is edited in the code editor the Script step uses (the
  `LuaEditor` hook, CodeMirror), in its `json_template` language: JSON
  colouring with the placeholders (`${…}`, `{{…}}`) marked, and **Format**,
  which pretty-prints the body with the placeholders set aside
  (`"code-editor:format"` on the textarea; a line says so when it is not
  JSON). The textarea stays the form's field; without JavaScript, or until
  the bundle has loaded, it is shown and used as it is.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings`, `errors`, `read_only`, `notify`, and `name_hints` and
  `steps_before`, from which every template field suggests the `${…}`
  references (`Editor.TemplateSuggestions.for_step/1`): Status, Content
  type and a header's value as a `SuggestInput`, the Body in the code
  editor's own completion (`data-fields`); it ignores the others the
  pipeline editor passes every step editor. Every field reports as it is
  typed (`change`, its own `phx-change` inside the pipeline form, `_target`
  naming it); header rows are added and removed with `add_header` and
  `remove_header`. The content type, a header's name and its value
  suggest the common response headers and their typical values
  (`Editor.HeaderSuggestions`), a value as a whole one beside the
  references. Text is kept as typed: a status that is neither a number
  nor a template, or a header without a name, is refused by name on save.
  The new settings go to the pipeline editor with
  `PipelinesLive.Editor.notify_step_settings_changed/2`, blank keys left out.
  """
  use AlterneraProxyWeb, :live_component
  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]
  require Logger

  alias AlterneraProxy.Plugin.Editor.ByMatch
  alias AlterneraProxy.Plugin.Editor.HeaderSuggestions
  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxy.Plugin.Editor.TemplateSuggestions
  alias AlterneraProxy.Plugins.Respond
  alias AlterneraProxyWeb.Components.EditorFind
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepFields

  @body_sources [{"text", "Text"}, {"from", "From"}]

  @input_class "alternera-input-sm w-full"

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:errors, fn -> [] end)
     |> assign_new(:configured, fn -> %{} end)
     |> assign_new(:read_only, fn -> false end)
     |> assign_new(:editing_in, fn -> nil end)
     |> assign_new(:name_hints, fn -> %{} end)
     |> assign_new(:json_paths, fn -> %{} end)
     |> assign_new(:steps_before, fn -> [] end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "RespondEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    prefix = socket.assigns.prefix
    value = Map.fetch!(params, name)
    settings = settings(socket.assigns.settings)

    case String.replace_prefix(name, prefix <> "-", "") do
      "status" ->
        put_settings(socket, put_text(settings, "status", status_value(value)))

      "body" ->
        put_settings(socket, put_text(settings, "body", value))

      "content-type" ->
        put_settings(socket, put_text(settings, "content_type", String.trim(value)))

      "body-source" ->
        put_settings(socket, put_body_source(settings, value, side(socket.assigns.settings)))

      "header-" <> rest ->
        case String.split(rest, "-", parts: 2) do
          [row, part] when part in ["name", "value"] ->
            header_change(socket, settings, row, part, value)

          _ ->
            ignore(socket, name)
        end

      _other ->
        ignore(socket, name)
    end
  end

  # The Body's From picker (`LocationPicker`): a place read replaces the
  # Body text. The picker drops a role that is the side's whole body (its
  # default), which here is still a place, so it is put back.
  def handle_event("location", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)
    side = side(raw)

    case LocationPicker.changed(params, prefix, %{"source" => settings["body_from"]}, side) do
      {:ok, changed} ->
        from =
          changed
          |> Map.get("source", %{"in" => LocationPicker.default_body("source", side)})
          |> error_field(settings["body_from"])

        put_settings(socket, settings |> Map.delete("body") |> Map.put("body_from", from))

      :error ->
        Logger.warning("RespondEditor ignored a location change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  def handle_event("add_header", _params, socket) do
    settings = settings(socket.assigns.settings)
    headers = Map.get(settings, "headers", []) ++ [%{"name" => "", "value" => ""}]
    put_settings(socket, Map.put(settings, "headers", headers))
  end

  def handle_event("remove_header", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)
    headers = Map.get(settings, "headers", [])

    case Integer.parse(to_string(row)) do
      {at, ""} when at >= 0 and at < length(headers) ->
        put_settings(socket, put_list(settings, "headers", List.delete_at(headers, at)))

      _ ->
        ignore(socket, "remove_header #{inspect(row)}")
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("RespondEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  defp header_change(socket, settings, row, part, value) do
    headers = Map.get(settings, "headers", [])

    case Integer.parse(row) do
      {at, ""} when at >= 0 and at < length(headers) ->
        headers = List.update_at(headers, at, &Map.put(&1, part, value))
        put_settings(socket, Map.put(settings, "headers", headers))

      _ ->
        ignore(socket, "header #{row}")
    end
  end

  defp ignore(socket, what) do
    Logger.warning("RespondEditor ignored a change of #{what}")
    {:noreply, socket}
  end

  # A status as typed: a whole number is stored as one, a template (or
  # anything else, for save to refuse) as text.
  defp status_value(value) do
    trimmed = String.trim(value)

    case Integer.parse(trimmed) do
      {status, ""} -> status
      _ -> trimmed
    end
  end

  defp put_text(settings, key, value) when value in ["", nil], do: Map.delete(settings, key)
  defp put_text(settings, key, value), do: Map.put(settings, key, value)

  defp put_list(settings, key, []), do: Map.delete(settings, key)
  defp put_list(settings, key, list), do: Map.put(settings, key, list)

  # Body: Text drops the place (the Body text applies); From reads the
  # side's whole body until another place is picked.
  defp put_body_source(settings, "from", side) do
    settings
    |> Map.delete("body")
    |> Map.put_new("body_from", %{"in" => LocationPicker.default_body("source", side)})
  end

  defp put_body_source(settings, _text, _side), do: Map.delete(settings, "body_from")

  # An error field needs a name: picked as the kind, it reads the message.
  # One already an error field keeps what is typed, blank included, so a
  # cleared name is not filled in again under the cursor (save refuses it).
  defp error_field(%{"in" => "error"} = location, previous)
       when not is_map_key(location, "name") do
    case previous do
      %{"in" => "error"} -> location
      _other -> Map.put(location, "name", "message")
    end
  end

  defp error_field(location, _previous), do: location

  # The step's side, which the pipeline editor puts in `direction`
  # (`Editor.Draft.editor_settings/3`): what a place may be read from.
  defp side(%{"direction" => direction}) when direction in ["request", "response", "answer"],
    do: direction

  defp side(_settings), do: "answer"

  # The places a body is read from: the picker's sources on the side, and
  # the two Respond adds, an error field and the response status (not in a
  # request section, where there is no response yet).
  defp body_kinds(side) do
    LocationPicker.kinds("source", side) ++
      [{"error", "Error field"}] ++
      if(side == "request", do: [], else: [{"response_status", "Response status"}])
  end

  defp put_settings(socket, settings) do
    if settings == settings(socket.assigns.settings) do
      {:noreply, socket}
    else
      Editor.notify_step_settings_changed(socket.assigns, settings)
      {:noreply, assign(socket, :settings, settings)}
    end
  end

  # Only the keys the plugin reads, string keys.
  defp settings(settings) when is_map(settings) do
    settings
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    # `direction` too: the section's side, which the picker reads after a
    # change as before it (the pipeline editor strips it on save).
    |> Map.take(~w(status headers body body_from content_type direction))
    |> Map.update("headers", [], fn
      list when is_list(list) -> Enum.filter(list, &is_map/1)
      _ -> []
    end)
    |> then(fn settings ->
      if settings["headers"] == [], do: Map.delete(settings, "headers"), else: settings
    end)
  end

  defp settings(_settings), do: %{}

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: value
  defp text(value), do: to_string(value)

  @impl true
  def render(assigns) do
    # The From Configuration fields' context (`ByMatch.context/3`).
    assigns =
      assign(
        assigns,
        :by_match,
        ByMatch.context(Respond, assigns[:configured], assigns[:settings])
      )

    settings = settings(assigns.settings)
    side = side(assigns.settings)

    template_entries = TemplateSuggestions.step_entries(assigns)

    assigns =
      assign(assigns,
        values: settings,
        headers: Map.get(settings, "headers", []),
        body_source: if(is_map(settings["body_from"]), do: "from", else: "text"),
        body_sources: @body_sources,
        side: side,
        picker_settings: %{"source" => settings["body_from"]},
        header_names: HeaderSuggestions.names_json(:response),
        content_types:
          TemplateSuggestions.json(
            HeaderSuggestions.values(:response, "Content-Type"),
            template_entries
          ),
        template_entries: template_entries,
        template_suggestions: TemplateSuggestions.json([], template_entries),
        input_class: @input_class
      )

    ~H"""
    <div id={@id} data-step-editor="respond" class="group/code">
      <StepFields.section_toggle id={@id} editing={@editing_in}>
        Configuration
      </StepFields.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Answers the exchange. In Before it answers early and the upstream is not contacted; in Implementation it is the response the pipeline makes; in After it replaces the response that came back; in a catch or On error it answers the error. Values are templates: <code class="font-mono">{template_example(:var)}</code>, <code class="font-mono">{template_example(:error)}</code>.
        </p>
        <div class="grid grid-cols-1 sm:grid-cols-2 gap-3">
          <div>
            <label for={"#{@prefix}-status"} class={label_class()}>Status</label>
            <.suggest_input
              id={"#{@prefix}-status"}
              name={"#{@prefix}-status"}
              value={text(@values["status"])}
              mode="template"
              suggestions={@template_suggestions}
              {ByMatch.field(@by_match, "status", default: "200")}
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={[@input_class, "font-mono"]}
            />
          </div>
          <div>
            <label for={"#{@prefix}-content-type"} class={label_class()}>Content type</label>
            <.suggest_input
              id={"#{@prefix}-content-type"}
              name={"#{@prefix}-content-type"}
              value={text(@values["content_type"])}
              mode="template"
              suggestions={@content_types}
              {ByMatch.field(@by_match, "content_type", example: "application/json", fallback: "application/json")}
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={[@input_class, "font-mono"]}
            />
          </div>
        </div>

        <div id={"#{@prefix}-headers"}>
          <div class="flex items-center justify-between">
            <span class={label_class()}>Headers</span>
            <button
              type="button"
              id={"#{@prefix}-header-add"}
              phx-click="add_header"
              phx-target={@myself}
              class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
            >
              <.icon name="hero-plus" class="w-3 h-3" /> Add header
            </button>
          </div>
          <p
            :if={@headers == [] and not ByMatch.configurable?(Respond, "headers")}
            class="text-xs text-gray-500 dark:text-gray-300"
          >
            No headers.
          </p>
          <ByMatch.empty_hint
            id={"#{@prefix}-headers-by-match"}
            plugin={Respond}
            key="headers"
            value={@headers}
            class="text-xs text-gray-500 dark:text-gray-300"
          />
          <div
            :for={{header, row} <- Enum.with_index(@headers)}
            id={"#{@prefix}-header-#{row}"}
            class="mt-1 flex items-center gap-2"
          >
            <.suggest_input
              id={"#{@prefix}-header-#{row}-name"}
              name={"#{@prefix}-header-#{row}-name"}
              value={text(header["name"])}
              suggestions={@header_names}
              placeholder="Name"
              aria-label={"Header #{row + 1} name"}
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={[@input_class, "font-mono"]}
              wrapper_class="flex-1 min-w-0"
            />
            <.suggest_input
              id={"#{@prefix}-header-#{row}-value"}
              name={"#{@prefix}-header-#{row}-value"}
              value={text(header["value"])}
              mode="template"
              suggestions={
                TemplateSuggestions.json(
                  HeaderSuggestions.values(:response, text(header["name"])),
                  @template_entries
                )
              }
              placeholder="Value"
              aria-label={"Header #{row + 1} value"}
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={[@input_class, "font-mono"]}
              wrapper_class="flex-1 min-w-0"
            />
            <button
              type="button"
              id={"#{@prefix}-header-#{row}-remove"}
              phx-click="remove_header"
              phx-value-row={row}
              phx-target={@myself}
              aria-label={"Remove header #{row + 1}"}
              class="p-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
            >
              <.icon name="hero-trash" class="h-3 w-3" />
            </button>
          </div>
        </div>

        <div>
          <label for={"#{@prefix}-body-source"} class={label_class()}>Body source</label>
          <select
            id={"#{@prefix}-body-source"}
            name={"#{@prefix}-body-source"}
            phx-change="change"
            phx-target={@myself}
            class="alternera-input-sm"
          >
            <option
              :for={{value, label} <- @body_sources}
              value={value}
              selected={value == @body_source}
            >
              {label}
            </option>
          </select>
        </div>

        <LocationPicker.grid :if={@body_source == "from"} id={"#{@prefix}-locations"}>
          <LocationPicker.picker
            prefix={@prefix}
            role="source"
            label="From"
            error={LocationPicker.error_for(@errors, "source")}
            errors={@errors}
            side={@side}
            kinds={body_kinds(@side)}
            settings={@picker_settings}
            hints={LocationPicker.hints(@name_hints, @json_paths)}
            target={@myself}
            input_class={@input_class}
            steps_before={@steps_before}
          />
        </LocationPicker.grid>

        <div :if={@body_source == "text"}>
          <div class="flex items-center justify-between mb-1">
            <label id={"#{@prefix}-body-label"} for={"#{@prefix}-body"} class={label_class()}>
              Body
            </label>
            <EditorFind.editor_find
              id={"#{@prefix}-body-find"}
              target_id={"#{@prefix}-body"}
              placeholder="Find in body"
              input_class="w-40"
              class="ml-auto mr-2"
            />
            <%!-- Pretty-prints the body in the editor; the placeholders
              (`${…}`, `{{…}}`) are set aside while the JSON is parsed. --%>
            <button
              :if={not @read_only}
              type="button"
              id={"#{@prefix}-body-format"}
              phx-click={JS.dispatch("code-editor:format", to: "##{@prefix}-body")}
              title="Format the JSON body"
              class="text-xs px-2 py-0.5 text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:bg-blue-50 dark:hover:bg-blue-900/20 rounded transition-colors"
            >
              <.icon name="hero-sparkles" class="w-3 h-3 inline mr-1" /> Format
            </button>
          </div>
          <%!-- The code editor (LuaEditor in its json_template language,
            CodeMirror) draws into this element and hides the textarea, which
            stays the form's field: JSON colouring, the placeholders marked. --%>
          <div id={"#{@prefix}-body-cm"} phx-update="ignore"></div>
          <textarea
            id={"#{@prefix}-body"}
            name={"#{@prefix}-body"}
            rows="4"
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            phx-hook="LuaEditor"
            data-language="json_template"
            data-find="true"
            data-fields={@template_suggestions}
            data-editor-parent={"#{@prefix}-body-cm"}
            data-editor-src={~p"/assets/js/lua_editor.js"}
            data-labelled-by={"#{@prefix}-body-label"}
            data-read-only={to_string(@read_only)}
            data-format-error={"#{@prefix}-body-format-error"}
            {ByMatch.field(@by_match, "body", fallback: body_placeholder())}
            class={[@input_class, "font-mono text-xs"]}
          >{Phoenix.HTML.Form.normalize_value("textarea", text(@values["body"]))}</textarea>
          <p
            id={"#{@prefix}-body-format-error"}
            hidden
            class="mt-1 text-xs text-amber-700 dark:text-amber-300"
          >
            Not JSON, so it was left as it is.
          </p>
        </div>
      </div>
    </div>
    """
  end

  defp template_example(:var), do: "${var.name}"
  defp template_example(:error), do: "${error.status}"

  defp body_placeholder, do: ~s({"status":"UP"})

  defp label_class, do: "block text-xs font-medium text-gray-700 dark:text-gray-300"
end
