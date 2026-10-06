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

  The help above the controls names the two globals (`body`,
  `content_type`), what the script must return (and the second value that
  sets the content type), and the JSON helpers. The pipeline editor also swaps the starter on a
  direction change while the source is still unedited.

  Assigns from the pipeline editor: `id`, `index` (every DOM id and input
  name here starts with `pipeline-step-<index>`), `settings`, `errors`,
  `tenant_id`, `read_only`, `step_input?`, `starter` (the source last
  generated for the step, or nil) and `notify` (it ignores the others the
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
      |> then(&if(replaced?, do: assign(&1, check: nil, generate_note: nil), else: &1))
      |> assign(:prefix, "pipeline-step-#{assigns[:index] || socket.assigns[:index]}")

    {:ok, socket}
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

    assigns =
      assign(assigns,
        direction: settings["direction"],
        source: settings["source"],
        input_class: @input_class,
        max_kib: div(Script.Settings.max_source_bytes(), 1024)
      )

    ~H"""
    <div id={@id} data-step-editor="script" class="space-y-4">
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
        <textarea
          id={"#{@prefix}-source"}
          name={"#{@prefix}-source"}
          phx-change="change"
          phx-debounce="500"
          phx-target={@myself}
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

      <Editor.step_errors index={@index} errors={@errors} />
    </div>
    """
  end
end
