defmodule ReactiveProxyWeb.PipelinesLive.Plugins.ScriptEditor do
  @moduledoc """
  Editor for a Script step's settings (`ReactiveProxy.Plugins.Script`),
  mounted by the pipeline editor once per step: the direction, the language
  (always `lua`, shown as fixed text and kept in the settings) and the Lua
  source in a monospace textarea.

  The source reports as it is typed (`change`, debounced 500 ms) and is
  stored as typed. Each change is parsed with `Plugins.Script.init/1`, which
  only parses (it never runs the script), and a refusal is shown under the
  textarea with its line while there is no save error to show; the save's
  own refusal arrives in `errors` and is shown under the step.

  "Generate from step input" (`generate`, shown while the pipeline editor
  has an exchange to preview against) asks the pipeline editor
  (`PipelinesLive.Editor.request_step_input/1`) to put the starter script
  of the step's input in the source: a script that returns the body this
  step gets (the exchange's body on its side as the earlier steps leave
  it) unchanged: for JSON one that decodes it, rebuilds it from its key
  names and encodes it again, and `return body` otherwise
  (`Plugins.Script.Starter`). It asks first (`data-confirm`)
  when the source is neither empty nor that starter. When there is no
  input body the pipeline editor sends back a `generate_note`, shown under
  the button until the source or the direction changes.

  The help above the controls (collapsed under a **Help** toggle,
  `Editor.disclosure/1`, its state remembered per browser) names the two globals (`body`,
  `content_type`), what the script must return (and the second value that
  sets the content type), and the JSON helpers. The pipeline editor also swaps the starter on a
  direction change while the source is still unedited.

  The source is edited in a code editor (the `LuaEditor` hook,
  `assets/js/hooks/lua_editor.js`, CodeMirror in the separate
  `lua_editor.js` bundle): Lua colouring, completion of the globals, the
  helper tables and the step input's JSON fields (`data-fields`, the
  `json_paths` of the step's side: key names and array positions, never
  values), and a marker on the line the check or the save names
  (`data-error-line`, `data-error-message`). The textarea stays the form's
  field; the editor hides it and writes every edit into it, so the
  `change` event, its debounce and the copy button read it as before.
  A source the pipeline editor replaces reaches the editor as the
  `"lua_editor:set"` event. Without JavaScript, or until the bundle has
  loaded, the textarea is shown and used as it is.

  Assigns from the pipeline editor: `id`, `index` (every DOM id and input
  name here starts with `pipeline-step-<index>`), `settings`, `errors`,
  `tenant_id`, `read_only`, `step_input?`, `json_paths`, `starter` (the
  source last generated for the step, or nil) and `notify` (it ignores the others the
  pipeline editor passes every step editor). The new settings go to the pipeline
  editor with `PipelinesLive.Editor.notify_step_settings_changed/2` as
  `%{"direction" => …, "language" => "lua", "source" => …}`. A read-only
  editor refuses every event, Generate included, as the other step editors
  do (the pipeline editor's fieldset disables its buttons).
  """
  use ReactiveProxyWeb, :live_component
  require Logger

  alias ReactiveProxy.Plugins.Script
  alias ReactiveProxyWeb.PipelinesLive.Editor

  @impl true
  def update(assigns, socket) do
    # A source the pipeline editor replaced (a starter) is not the one the
    # check was made for.
    replaced? =
      Map.has_key?(assigns, :settings) and Map.has_key?(socket.assigns, :settings) and
        source_of(assigns.settings) != source_of(socket.assigns.settings)

    socket =
      socket
      |> assign(assigns)
      |> assign_new(:errors, fn -> [] end)
      |> assign_new(:read_only, fn -> false end)
      |> assign_new(:step_input?, fn -> false end)
      |> assign_new(:starter, fn -> nil end)
      |> assign_new(:generate_note, fn -> nil end)
      |> assign_new(:check, fn -> nil end)
      |> assign_new(:json_paths, fn -> %{} end)
      |> then(&if(replaced?, do: assign(&1, check: nil, generate_note: nil), else: &1))
      |> assign(:prefix, "pipeline-step-#{assigns[:index] || socket.assigns[:index]}")

    # The code editor over the textarea takes a replaced source from this
    # event, whatever it holds (see assets/js/hooks/lua_editor.js).
    if replaced? do
      {:ok,
       push_event(socket, "lua_editor:set", %{
         id: "#{socket.assigns.prefix}-source",
         source: source_of(socket.assigns.settings)
       })}
    else
      {:ok, socket}
    end
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "ScriptEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  # A field's change. The payload carries the whole pipeline form;
  # `_target` names the input that changed.
  def handle_event("change", params, socket) do
    prefix = socket.assigns.prefix

    with {:ok, field} <- changed_input(params, prefix),
         value when is_binary(value) <- Map.get(params, "#{prefix}-#{field}") do
      typed(socket, field, value)
    else
      _ ->
        Logger.warning("ScriptEditor ignored a field change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  def handle_event("generate", _params, socket) do
    Editor.request_step_input(socket.assigns)
    {:noreply, socket}
  end

  def handle_event(event, params, socket) do
    Logger.warning("ScriptEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # The input a change event is about: `_target`, or, without one, the only
  # input of this step among the params.
  defp changed_input(%{"_target" => [name]} = params, prefix) when is_map_key(params, name),
    do: field_of(name, prefix)

  defp changed_input(params, prefix) do
    case params
         |> Map.keys()
         |> Enum.map(&field_of(&1, prefix))
         |> Enum.filter(&match?({:ok, _}, &1)) do
      [field] -> field
      _ -> :error
    end
  end

  defp field_of(name, prefix) when is_binary(name) do
    case String.split(name, prefix <> "-", parts: 2) do
      ["", field] when field in ~w(direction source) -> {:ok, field}
      _ -> :error
    end
  end

  defp field_of(_name, _prefix), do: :error

  # The pipeline editor swaps an unedited starter for the other side's.
  defp typed(socket, "direction", value) when value in ["request", "response"] do
    socket
    |> assign(:generate_note, nil)
    |> put_settings(Map.put(settings(socket.assigns.settings), "direction", value))
  end

  defp typed(socket, "direction", value) do
    Logger.warning("ScriptEditor ignored a direction change to #{inspect(value)}")
    {:noreply, socket}
  end

  defp typed(socket, "source", value) do
    settings = Map.put(settings(socket.assigns.settings), "source", value)

    check =
      case Script.init(settings) do
        {:ok, _opts} ->
          nil

        {:error, messages} ->
          Logger.warning(
            "ScriptEditor: the source as typed is refused: #{Enum.join(messages, "; ")}"
          )

          messages
      end

    socket |> assign(check: check, generate_note: nil) |> put_settings(settings)
  end

  # The pipeline editor hears of a change only when the settings changed.
  defp put_settings(socket, settings) do
    if settings == socket.assigns.settings do
      {:noreply, socket}
    else
      Editor.notify_step_settings_changed(socket.assigns, settings)
      {:noreply, assign(socket, :settings, settings)}
    end
  end

  # Only the keys the plugin reads, string keys, the language always lua.
  defp settings(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    %{
      "direction" => Map.get(settings, "direction", "request"),
      "language" => "lua",
      "source" => Map.get(settings, "source", "")
    }
  end

  defp settings(_settings), do: settings(%{})

  defp source_of(settings), do: settings(settings)["source"]

  # The JSON paths of the step's side of the preview exchange (`$.a.0.b`,
  # key names and array positions, never values), for the code editor's
  # field completions after `input.`; nil without any.
  defp fields_json(json_paths, direction) do
    case Map.get(json_paths || %{}, String.to_existing_atom(direction), []) do
      [] -> nil
      paths -> Jason.encode!(paths)
    end
  end

  # The line and message the code editor marks: the first message naming a
  # line (`line 3: syntax error before: end`), from the save's refusal when
  # there is one, else from the check of the source as typed. Luerl counts
  # lines from the script's first line, as the editor does.
  defp error_marker(check, errors) do
    messages = if errors != [], do: errors, else: check || []

    Enum.find_value(messages, {nil, nil}, fn message ->
      case Regex.run(~r/line (\d+): (.*)/s, to_string(message)) do
        [_all, line, text] -> {line, text}
        nil -> nil
      end
    end)
  end

  # Generating over a source that is neither empty nor the starter itself
  # asks first.
  defp generate_confirm(source, starter) do
    if String.trim(source) != "" and source != starter,
      do: "Replace the script with one built from this step's input body?"
  end

  @input_class "w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"

  @impl true
  def render(assigns) do
    settings = settings(assigns.settings)

    {error_line, error_message} = error_marker(assigns.check, assigns.errors)

    assigns =
      assign(assigns,
        direction: settings["direction"],
        source: settings["source"],
        input_class: @input_class,
        max_kib: div(Script.Settings.max_source_bytes(), 1024),
        fields_json: fields_json(assigns.json_paths, settings["direction"]),
        error_line: error_line,
        error_message: error_message
      )

    ~H"""
    <div id={@id} data-step-editor="script" class="space-y-2">
      <Editor.disclosure
        id={"#{@prefix}-help-section"}
        label="Help"
        remember="pipelineEditor.help.script"
      >
        <div id={"#{@prefix}-help"} class="text-xs text-gray-500 dark:text-gray-300 space-y-1">
          <p>
            The script gets <code class="font-mono">body</code>
            (the body as a string) and <code class="font-mono">content_type</code>
            (its Content-Type, or nil). It returns the new body as a string, or nothing to leave the body unchanged; any other result fails the step.
          </p>
          <p>
            For JSON, decode with <code class="font-mono">json.decode(body)</code>
            and return <code class="font-mono">json.encode(...)</code>. A second return value sets the Content-Type header: <code class="font-mono">return json.encode(rows), "application/json"</code>; without one it stays as it was.
          </p>
          <p>
            For XML, <code class="font-mono">xml.decode(body)</code>
            gives an element tree (<code class="font-mono">name</code>, <code class="font-mono">attrs</code>, <code class="font-mono">children</code>) and
            <code class="font-mono">xml.encode(tree)</code>
            writes it back; <code class="font-mono">xml.find</code>, <code class="font-mono">xml.findall</code>, <code class="font-mono">xml.text</code>, <code class="font-mono">xml.attr</code>,
            <code class="font-mono">xml.element</code>
            and <code class="font-mono">xml.totable</code>
            (for JSON) work on it.
          </p>
        </div>
      </Editor.disclosure>

      <div id={"#{@prefix}-code"} class="group/code">
        <Editor.section_toggle id={"#{@prefix}-code"}>Configuration</Editor.section_toggle>
        <div id={"#{@prefix}-code-content"} class="mt-2 space-y-4 group-data-[collapsed]/code:hidden">
          <div class="flex flex-wrap items-center gap-3">
            <select
              id={"#{@prefix}-direction"}
              name={"#{@prefix}-direction"}
              phx-change="change"
              phx-target={@myself}
              aria-label="Direction"
              class="px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            >
              <option value="request" selected={@direction == "request"}>Request body</option>
              <option value="response" selected={@direction == "response"}>Response body</option>
            </select>
            <span id={"#{@prefix}-language"} class="text-xs text-gray-600 dark:text-gray-300">
              Language: <span class="font-mono">Lua</span>
            </span>
            <button
              :if={@step_input?}
              type="button"
              id={"#{@prefix}-generate"}
              phx-click="generate"
              phx-target={@myself}
              data-confirm={generate_confirm(@source, @starter)}
              title="Build a script that returns this step's input body unchanged, from the linked exchange after the earlier steps"
              class="px-2 py-1 text-xs font-medium text-blue-700 border border-blue-300 rounded hover:bg-blue-50 dark:text-blue-300 dark:border-blue-700 dark:hover:bg-gray-700"
            >
              Generate from step input
            </button>
          </div>
          <p
            :if={@generate_note}
            id={"#{@prefix}-generate-note"}
            class="text-xs text-amber-700 dark:text-amber-300"
          >
            {@generate_note}
          </p>

          <div>
            <div class="flex items-center justify-between mb-1">
              <label
                id={"#{@prefix}-source-label"}
                for={"#{@prefix}-source"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                Source (at most {@max_kib} KiB)
              </label>
              <%!-- Copies the source as it stands in the field, typed but not
                yet sent included (`CopyContent` reads a field's value). --%>
              <button
                type="button"
                id={"#{@prefix}-source-copy"}
                phx-hook="CopyContent"
                data-copy-selector={"##{@prefix}-source"}
                title="Copy the script"
                aria-label="Copy the script"
                class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-300 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
              >
                <.icon name="hero-clipboard-document" class="w-4 h-4" />
              </button>
            </div>
            <%!-- The code editor (LuaEditor, CodeMirror) draws into this element
              and hides the textarea, which stays the form's field: the hook
              writes every edit into it. Its data-* attributes reach the
              editor on each patch; data-fields carries JSON key paths only. --%>
            <div id={"#{@prefix}-source-cm"} phx-update="ignore" data-lua-editor></div>
            <textarea
              id={"#{@prefix}-source"}
              name={"#{@prefix}-source"}
              phx-change="change"
              phx-debounce="500"
              phx-target={@myself}
              phx-hook="LuaEditor"
              data-editor-parent={"#{@prefix}-source-cm"}
              data-editor-src={~p"/assets/js/lua_editor.js"}
              data-labelled-by={"#{@prefix}-source-label"}
              data-read-only={to_string(@read_only)}
              data-fields={@fields_json}
              data-error-line={@error_line}
              data-error-message={@error_message}
              rows="12"
              spellcheck="false"
              autocomplete="off"
              class={[@input_class, "font-mono text-xs leading-5"]}
            >{@source}</textarea>
            <ul
              :if={@check && @errors == []}
              id={"#{@prefix}-check"}
              class="mt-1 text-xs text-red-600 dark:text-red-400 space-y-1"
            >
              <li :for={message <- @check}>{message}</li>
            </ul>
          </div>
        </div>
      </div>

      <Editor.step_errors index={@index} errors={@errors} />
    </div>
    """
  end
end
