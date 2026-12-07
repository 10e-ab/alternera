defmodule AlterneraWeb.PipelinesLive.Plugins.FailEditor do
  @moduledoc """
  Editor for a Fail step's settings (`Alternera.Plugins.Fail`), mounted
  by the pipeline editor once per step: **Error type** (a slug; blank is
  `failed`), **Message** (a template), **Status** (100..599, optional:
  the error's `error.status`, which On error can answer with) and
  **Error target** (a template, optional: what in the request the error is
  about, the `target` of the error answer).

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings`, `errors`, `setting_errors` (each refusal under the field
  its key names), `read_only`, `notify`, and `name_hints` and
  `steps_before`, from which Message and Error target suggest the `${…}`
  references (`Editor.TemplateSuggestions.for_step/1`); it ignores the
  others. It is on the editor base (`use Alternera.Plugin.Editor`), which
  refuses every event while read only and logs one it does not take.
  Every field reports as it is typed (`change`, `_target` naming it) and is
  kept as typed: a type that is not a slug or a status that is not a
  number is refused by name on save. Blank fields are left out of the
  settings, which go to the pipeline editor through the base's
  `put_settings/2`.
  """
  use Alternera.Plugin.Editor

  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias Alternera.Pipelines.Runner.Error, as: RunnerError
  alias Alternera.Plugin.Editor.ByMatch
  alias Alternera.Plugin.Editor.RowErrors
  alias Alternera.Plugin.Editor.TemplateSuggestions
  alias Alternera.Plugins.Fail
  alias AlterneraWeb.PipelinesLive.Editor.StepFields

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
     |> update_props(assigns)
     |> assign_new(:configured, fn -> %{} end)
     |> assign_new(:editing_in, fn -> nil end)}
  end

  @impl true
  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    suffix = String.replace_prefix(name, socket.assigns.prefix <> "-", "")

    case Map.fetch(@fields, suffix) do
      {:ok, key} ->
        settings = put(settings(socket.assigns.settings), key, Map.fetch!(params, name))

        if settings == settings(socket.assigns.settings),
          do: {:noreply, socket},
          else: {:noreply, put_settings(socket, settings)}

      :error ->
        Logger.warning("FailEditor ignored a change of #{name}")
        {:noreply, socket}
    end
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
        type_suggestions: type_suggestions(),
        error: &field_error(assigns.setting_errors, &1)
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
              class={[@input_class, "font-mono", @error.("type") && "alternera-input-error"]}
            />
            <p
              :if={@error.("type")}
              id={"#{@prefix}-type-error"}
              class="mt-1 text-xs text-red-600 dark:text-red-400"
            >
              {@error.("type")}
            </p>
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
            <p
              :if={@error.("status")}
              id={"#{@prefix}-status-error"}
              class="mt-1 text-xs text-red-600 dark:text-red-400"
            >
              {@error.("status")}
            </p>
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
          <p
            :if={@error.("message")}
            id={"#{@prefix}-message-error"}
            class="mt-1 text-xs text-red-600 dark:text-red-400"
          >
            {@error.("message")}
          </p>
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
          <p
            :if={@error.("error_target")}
            id={"#{@prefix}-error-target-error"}
            class="mt-1 text-xs text-red-600 dark:text-red-400"
          >
            {@error.("error_target")}
          </p>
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

  defp field_error(setting_errors, key) do
    case RowErrors.at(setting_errors, [key]) do
      nil -> nil
      error -> RowErrors.field_text(error)
    end
  end

  defp label_class, do: "block text-xs font-medium text-gray-700 dark:text-gray-300"
end
