defmodule AlterneraProxyWeb.PipelinesLive.Plugins.FailEditor do
  @moduledoc """
  Editor for a Fail step's settings (`AlterneraProxy.Plugins.Fail`), mounted
  by the pipeline editor once per step: **Error type** (a slug; blank is
  `failed`), **Message** (a template), **Status** (100..599, optional:
  the error's `error.status`, which On error can answer with) and
  **Error target** (a template, optional: what in the request the error is
  about, the `target` of the error answer).

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings`, `errors`, `read_only`, `notify`, and `name_hints` and
  `steps_before`, from which Message and Error target suggest the `${…}`
  references (`Editor.TemplateSuggestions.for_step/1`); it ignores the
  others. Every field reports as it is typed (`change`, `_target` naming it) and is
  kept as typed: a type that is not a slug or a status that is not a
  number is refused by name on save. Blank fields are left out of the
  settings, which go to the pipeline editor with
  `PipelinesLive.Editor.notify_step_settings_changed/2`.
  """
  use AlterneraProxyWeb, :live_component
  require Logger

  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Pipelines.Runner.Error, as: RunnerError
  alias AlterneraProxy.Plugin.Editor.ByMatch
  alias AlterneraProxy.Plugin.Editor.TemplateSuggestions
  alias AlterneraProxy.Plugins.Fail
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepFields

  @fields %{
    "type" => "type",
    "message" => "message",
    "status" => "status",
    "error-target" => "error_target"
  }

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
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "FailEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    suffix = String.replace_prefix(name, socket.assigns.prefix <> "-", "")

    case Map.fetch(@fields, suffix) do
      {:ok, key} ->
        settings = put(settings(socket.assigns.settings), key, Map.fetch!(params, name))

        if settings == settings(socket.assigns.settings) do
          {:noreply, socket}
        else
          Editor.notify_step_settings_changed(socket.assigns, settings)
          {:noreply, assign(socket, :settings, settings)}
        end

      :error ->
        Logger.warning("FailEditor ignored a change of #{name}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("FailEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  defp put(settings, key, value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        Map.delete(settings, key)

      key == "status" ->
        case Integer.parse(trimmed) do
          {status, ""} -> Map.put(settings, key, status)
          _ -> Map.put(settings, key, trimmed)
        end

      key == "type" ->
        Map.put(settings, key, trimmed)

      true ->
        Map.put(settings, key, value)
    end
  end

  defp put(settings, _key, _value), do: settings

  defp settings(settings) when is_map(settings) do
    settings
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.take(~w(type message status error_target))
  end

  defp settings(_settings), do: %{}

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: value
  defp text(value), do: to_string(value)

  @impl true
  def render(assigns) do
    # The From Configuration fields' context (`ByMatch.context/3`).
    assigns =
      assign(assigns, :by_match, ByMatch.context(Fail, assigns[:configured], assigns[:settings]))

    assigns =
      assign(assigns,
        values: settings(assigns.settings),
        input_class: @input_class,
        template_suggestions: TemplateSuggestions.for_step(assigns),
        type_suggestions: type_suggestions()
      )

    ~H"""
    <div id={@id} data-step-editor="fail" class="group/code">
      <StepFields.section_toggle id={@id} editing={@editing_in}>
        Configuration
      </StepFields.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Raises an error on purpose: the nearest try whose catch matches takes it, else On error, else the exchange fails.
        </p>
        <div class="grid grid-cols-1 sm:grid-cols-[minmax(0,2fr)_minmax(0,1fr)] gap-3">
          <div>
            <label for={"#{@prefix}-type"} class={label_class()}>Error type</label>
            <.suggest_input
              id={"#{@prefix}-type"}
              name={"#{@prefix}-type"}
              value={text(@values["type"])}
              suggestions={@type_suggestions}
              placeholder="failed"
              spellcheck="false"
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={[@input_class, "font-mono"]}
            />
          </div>
          <div>
            <label for={"#{@prefix}-status"} class={label_class()}>Status</label>
            <input
              type="number"
              id={"#{@prefix}-status"}
              name={"#{@prefix}-status"}
              value={text(@values["status"])}
              min="100"
              max="599"
              {ByMatch.field(@by_match, "status", fallback: "(none)")}
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={@input_class}
            />
          </div>
        </div>
        <div>
          <label for={"#{@prefix}-message"} class={label_class()}>Message</label>
          <.suggest_input
            id={"#{@prefix}-message"}
            name={"#{@prefix}-message"}
            value={text(@values["message"])}
            mode="template"
            suggestions={@template_suggestions}
            {ByMatch.field(@by_match, "message", default: "failed on purpose", fallback: message_placeholder())}
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            class={@input_class}
          />
        </div>
        <div>
          <label for={"#{@prefix}-error-target"} class={label_class()}>Error target</label>
          <.suggest_input
            id={"#{@prefix}-error-target"}
            name={"#{@prefix}-error-target"}
            value={text(@values["error_target"])}
            mode="template"
            suggestions={@template_suggestions}
            {ByMatch.field(@by_match, "error_target", fallback: "(none) what the error is about: q, ${var.field}")}
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            class={[@input_class, "font-mono"]}
          />
        </div>
      </div>
    </div>
    """
  end

  defp message_placeholder, do: "failed on purpose (a template: ${path}, ${var.name})"

  # The proxy's own error types, which a catch already matches by name; a
  # type of the step's own is typed as it is.
  defp type_suggestions do
    Enum.map(RunnerError.types(), &%{value: &1.type, description: &1.description})
  end

  defp label_class, do: "block text-xs font-medium text-gray-700 dark:text-gray-300"
end
