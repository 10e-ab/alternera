defmodule ReactiveProxyWeb.PipelinesLive.Plugins.ValidateEditor do
  @moduledoc """
  Editor for a Validate step's settings (`ReactiveProxy.Plugins.Validate`),
  mounted by the pipeline editor once per step: **JSON Schema**, a
  textarea holding the schema as JSON.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings`, `errors`, `read_only` and `notify` (it ignores the others).
  The schema reports as it is typed (`change`): text that parses as a JSON
  object is the step's `schema`; any other text is kept as typed, shown
  with the parse problem under the field, and refused by name on save.
  The settings go to the pipeline editor with
  `PipelinesLive.Editor.notify_step_settings_changed/2`.
  """
  use ReactiveProxyWeb, :live_component
  require Logger

  alias ReactiveProxyWeb.PipelinesLive.Editor

  @input_class "w-full px-2 py-1 text-sm font-mono border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"

  @placeholder ~s({"type": "object", "required": ["id"]})

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:errors, fn -> [] end)
     |> assign_new(:read_only, fn -> false end)
     |> assign_new(:parse_error, fn -> nil end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "ValidateEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  def handle_event("change", params, socket) do
    name = socket.assigns.prefix <> "-schema"

    case Map.fetch(params, name) do
      {:ok, text} ->
        {schema, parse_error} = parse(text)
        settings = Map.put(settings(socket.assigns.settings), "schema", schema)
        Editor.notify_step_settings_changed(socket.assigns, settings)
        {:noreply, assign(socket, settings: settings, parse_error: parse_error)}

      :error ->
        Logger.warning("ValidateEditor ignored a change of #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("ValidateEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # The schema as typed: a JSON object, or the text with what is wrong.
  defp parse(text) do
    case Jason.decode(text) do
      {:ok, %{} = schema} -> {schema, nil}
      {:ok, _other} -> {text, "the schema must be a JSON object"}
      {:error, %Jason.DecodeError{} = error} -> {text, "not JSON: " <> Exception.message(error)}
    end
  end

  defp settings(settings) when is_map(settings) do
    settings
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.take(["schema"])
  end

  defp settings(_settings), do: %{}

  defp schema_text(%{"schema" => %{} = schema}), do: Jason.encode!(schema, pretty: true)
  defp schema_text(%{"schema" => text}) when is_binary(text), do: text
  defp schema_text(_settings), do: ""

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        text: schema_text(settings(assigns.settings)),
        input_class: @input_class,
        placeholder: @placeholder
      )

    ~H"""
    <div id={@id} data-step-editor="validate" class="group/code">
      <Editor.section_toggle id={@id}>Configuration</Editor.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-2 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Checks the body of this section's message against a JSON Schema (draft 4, 6 or 7). A body that does not match, is not JSON or could not be held fails with type validation and status 400 on a request, 502 on a response, which On error can answer with.
        </p>
        <label
          for={"#{@prefix}-schema"}
          class="block text-xs font-medium text-gray-700 dark:text-gray-300"
        >
          JSON Schema
        </label>
        <textarea
          id={"#{@prefix}-schema"}
          name={"#{@prefix}-schema"}
          rows="8"
          spellcheck="false"
          placeholder={@placeholder}
          phx-change="change"
          phx-debounce="400"
          phx-target={@myself}
          disabled={@read_only}
          class={@input_class}
        >{@text}</textarea>
        <p
          :if={@parse_error}
          id={"#{@prefix}-schema-error"}
          class="text-xs text-red-600 dark:text-red-400"
        >
          {@parse_error}
        </p>
      </div>
    </div>
    """
  end
end
