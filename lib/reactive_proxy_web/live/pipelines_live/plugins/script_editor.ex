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

  "Try it" runs the current source on a pasted JSON sample through
  `Plugins.Script.init/1` and `Plugins.Script.run/4`, the sandboxed path a
  body phase takes (its own process, heap and time limits), in a
  `start_async/3` task so the page stays live while it runs. It shows the
  result (pretty-printed when it is JSON) and the run time, or why the body
  would go on unchanged (a skip) or the step would fail (a result that
  cannot be written as JSON). It runs only on the button.

  Assigns from the pipeline editor: `id`, `index` (every DOM id and input
  name here starts with `pipeline-step-<index>`), `settings`, `errors`,
  `tenant_id`, `read_only` and `notify` (it ignores the others the pipeline
  editor passes every step editor). The new settings go to the pipeline
  editor with `PipelinesLive.Editor.notify_step_settings_changed/2` as
  `%{"direction" => …, "language" => "lua", "source" => …}`. A read-only
  editor refuses every event, Try it included, as the other step editors do
  (the pipeline editor's fieldset disables its buttons).
  """
  use ReactiveProxyWeb, :live_component
  require Logger

  alias ReactiveProxy.Plugins.Script
  alias ReactiveProxyWeb.PipelinesLive.Editor

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_new(:errors, fn -> [] end)
      |> assign_new(:read_only, fn -> false end)
      |> assign_new(:sample, fn -> "" end)
      |> assign_new(:try_result, fn -> nil end)
      |> assign_new(:trying, fn -> false end)
      |> assign_new(:check, fn -> nil end)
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

  def handle_event("try", _params, socket) do
    settings = settings(socket.assigns.settings)
    sample = socket.assigns.sample

    context = %{
      tenant_id: socket.assigns[:tenant_id],
      pipeline_id: nil,
      pipeline_name: "editor try-it",
      step: socket.assigns.index,
      phase: if(settings["direction"] == "response", do: :response_body, else: :request_body)
    }

    {:noreply,
     socket
     |> assign(:trying, true)
     |> start_async(:try_it, fn -> try_it(settings, sample, context) end)}
  end

  def handle_event(event, params, socket) do
    Logger.warning("ScriptEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  @impl true
  def handle_async(:try_it, {:ok, result}, socket) do
    {:noreply, assign(socket, trying: false, try_result: result)}
  end

  def handle_async(:try_it, {:exit, reason}, socket) do
    Logger.error("ScriptEditor Try it crashed: #{inspect(reason)}")

    {:noreply,
     assign(socket, trying: false, try_result: {:error, "The run stopped: #{inspect(reason)}"})}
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
      ["", field] when field in ~w(direction source sample) -> {:ok, field}
      _ -> :error
    end
  end

  defp field_of(_name, _prefix), do: :error

  defp typed(socket, "sample", value), do: {:noreply, assign(socket, :sample, value)}

  defp typed(socket, "direction", value) when value in ["request", "response"],
    do: put_settings(socket, Map.put(settings(socket.assigns.settings), "direction", value))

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

    socket |> assign(:check, check) |> put_settings(settings)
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

  # Runs in the async task. Answers `{:ok, output, time_us}`,
  # `{:skip, text}` or `{:error, text}`.
  defp try_it(settings, sample, context) do
    case Script.init(settings) do
      {:ok, opts} ->
        run(sample, opts, context)

      {:error, messages} ->
        message = Enum.join(messages, "; ")
        Logger.warning("ScriptEditor Try it: the script is refused: #{message}")
        {:error, message}
    end
  end

  defp run(sample, opts, context) do
    case Script.run(sample, opts, context) do
      {:ok, body, %{time_us: time_us}} ->
        {:ok, pretty(body), time_us}

      {:skip, reason} ->
        Logger.warning("ScriptEditor Try it: the step would skip: #{inspect(reason)}")
        {:skip, skip_text(reason)}
    end
  rescue
    error in ArgumentError ->
      Logger.warning("ScriptEditor Try it: the step would fail: #{Exception.message(error)}")
      {:error, Exception.message(error)}
  end

  defp pretty(body) do
    case Jason.decode(body, objects: :ordered_objects) do
      {:ok, json} -> Jason.encode!(json, pretty: true)
      {:error, _not_json} -> body
    end
  end

  defp skip_text(:not_json), do: "The sample is not JSON, so the step leaves the body as it is."

  defp skip_text(:no_result),
    do: "The script returned nothing (nil), so the step leaves the body as it is."

  defp skip_text(:timeout),
    do: "The script ran past its time limit and was stopped; the body goes on unchanged."

  defp skip_text(:memory_limit),
    do: "The script went over its memory limit and was stopped; the body goes on unchanged."

  defp skip_text(reason) when is_binary(reason),
    do: "The script failed (#{reason}); the body goes on unchanged."

  defp skip_text(reason), do: "Skipped: #{inspect(reason)}; the body goes on unchanged."

  defp format_time(us) when is_integer(us) and us >= 1000,
    do: "#{:erlang.float_to_binary(us / 1000, decimals: 1)} ms"

  defp format_time(us) when is_integer(us), do: "#{us} µs"
  defp format_time(_us), do: ""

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
      <p class="text-xs text-gray-500 dark:text-gray-300">
        The body, decoded from JSON, is the global <code class="font-mono">payload</code>; what the script returns becomes the new body. Returning nothing leaves the body as it is.
      </p>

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
      </div>

      <div>
        <label
          for={"#{@prefix}-source"}
          class="block text-xs font-medium text-gray-700 dark:text-gray-300 mb-1"
        >
          Source (at most {@max_kib} KiB)
        </label>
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

      <div
        id={"#{@prefix}-try"}
        class="p-3 space-y-2 bg-gray-50 dark:bg-gray-900/40 rounded"
      >
        <h5 class="text-xs font-medium text-gray-700 dark:text-gray-300">Try it</h5>
        <textarea
          id={"#{@prefix}-sample"}
          name={"#{@prefix}-sample"}
          phx-change="change"
          phx-debounce="300"
          phx-target={@myself}
          rows="5"
          spellcheck="false"
          aria-label="Sample JSON body"
          placeholder={~s(Paste a sample JSON body, e.g. {"items": [{"Id": 1}]})}
          class={[@input_class, "font-mono text-xs"]}
        >{@sample}</textarea>
        <button
          type="button"
          id={"#{@prefix}-try-run"}
          phx-click="try"
          phx-target={@myself}
          disabled={@trying}
          class="px-3 py-1 text-xs font-medium text-white bg-blue-600 rounded hover:bg-blue-700 disabled:opacity-50"
        >
          {if @trying, do: "Running...", else: "Run on sample"}
        </button>

        <%= case @try_result do %>
          <% {:ok, output, time_us} -> %>
            <div id={"#{@prefix}-try-output"} data-try-result="ok">
              <p class="text-xs text-gray-600 dark:text-gray-300">
                New body ({format_time(time_us)}):
              </p>
              <pre class="mt-1 p-2 max-h-80 overflow-auto text-xs font-mono whitespace-pre-wrap break-all bg-white dark:bg-gray-800 text-gray-800 dark:text-gray-200 border border-gray-200 dark:border-gray-700 rounded">{output}</pre>
            </div>
          <% {:skip, text} -> %>
            <p
              id={"#{@prefix}-try-skip"}
              data-try-result="skip"
              class="text-xs text-amber-700 dark:text-amber-300"
            >
              {text}
            </p>
          <% {:error, text} -> %>
            <p
              id={"#{@prefix}-try-error"}
              data-try-result="error"
              role="alert"
              class="text-xs text-red-600 dark:text-red-400 break-words"
            >
              {text}
            </p>
          <% nil -> %>
        <% end %>
      </div>

      <Editor.step_errors index={@index} errors={@errors} />
    </div>
    """
  end
end
