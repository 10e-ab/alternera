defmodule AlterneraProxyWeb.PipelinesLive.Plugins.RateLimitEditor do
  @moduledoc """
  Editor for a Rate limit step's settings (`AlterneraProxy.Plugins.RateLimit`),
  mounted by the pipeline editor once per step: **Requests** (1..1,000,000)
  per **Per seconds** (1..3600), **Burst** (optional: blank is Requests) and
  **Key** (a template, optional: blank is `${caller.key}`).

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings`, `errors`, `read_only`, `notify`, and `name_hints` and
  `steps_before`, from which Key suggests the `${…}` references
  (`Editor.TemplateSuggestions.for_step/1`); it ignores the others.
  Every field reports as it is typed (`change`, `_target` naming it) and is
  kept as typed: a number out of range or not a number is refused by name
  on save by the plugin's `init/1`, whose message the step card shows.
  Blank fields are left out of the settings, which go to the pipeline
  editor with `PipelinesLive.Editor.notify_step_settings_changed/2`.
  """
  use AlterneraProxyWeb, :live_component
  require Logger

  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Plugin.Editor.ByMatch
  alias AlterneraProxy.Plugin.Editor.TemplateSuggestions
  alias AlterneraProxy.Plugins.RateLimit
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepFields

  @fields %{
    "requests" => "requests",
    "per-seconds" => "per_seconds",
    "burst" => "burst",
    "key" => "key"
  }

  @integer_keys ~w(requests per_seconds burst)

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
      "RateLimitEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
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
        Logger.warning("RateLimitEditor ignored a change of #{name}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("RateLimitEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  defp put(settings, key, value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        Map.delete(settings, key)

      key in @integer_keys ->
        case Integer.parse(trimmed) do
          {number, ""} -> Map.put(settings, key, number)
          _ -> Map.put(settings, key, trimmed)
        end

      true ->
        Map.put(settings, key, value)
    end
  end

  defp put(settings, _key, _value), do: settings

  defp settings(settings) when is_map(settings) do
    settings
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.take(~w(requests per_seconds burst key))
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
        ByMatch.context(RateLimit, assigns[:configured], assigns[:settings])
      )

    assigns =
      assign(assigns,
        values: settings(assigns.settings),
        input_class: @input_class,
        template_suggestions: TemplateSuggestions.for_step(assigns)
      )

    ~H"""
    <div id={@id} data-step-editor="rate_limit" class="group/code">
      <StepFields.section_toggle id={@id} editing={@editing_in}>
        Configuration
      </StepFields.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Refuses a request at once (429, with Retry-After) when its key is over the rate; a try's catch or On error may answer otherwise.
        </p>
        <div class="grid grid-cols-1 sm:grid-cols-3 gap-3">
          <div>
            <label for={"#{@prefix}-requests"} class={label_class()}>Requests</label>
            <input
              type="number"
              id={"#{@prefix}-requests"}
              name={"#{@prefix}-requests"}
              value={text(@values["requests"])}
              min="1"
              max="1000000"
              {ByMatch.field(@by_match, "requests", example: "10")}
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={@input_class}
            />
            <ByMatch.note
              id={"#{@prefix}-requests-by-match"}
              plugin={RateLimit}
              key="requests"
              value={@values["requests"]}
            />
          </div>
          <div>
            <label for={"#{@prefix}-per-seconds"} class={label_class()}>Per seconds</label>
            <input
              type="number"
              id={"#{@prefix}-per-seconds"}
              name={"#{@prefix}-per-seconds"}
              value={text(@values["per_seconds"])}
              min="1"
              max="3600"
              {ByMatch.field(@by_match, "per_seconds", example: "1")}
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={@input_class}
            />
            <ByMatch.note
              id={"#{@prefix}-per-seconds-by-match"}
              plugin={RateLimit}
              key="per_seconds"
              value={@values["per_seconds"]}
            />
          </div>
          <div>
            <label for={"#{@prefix}-burst"} class={label_class()}>Burst</label>
            <input
              type="number"
              id={"#{@prefix}-burst"}
              name={"#{@prefix}-burst"}
              value={text(@values["burst"])}
              min="1"
              max="1000000"
              {ByMatch.field(@by_match, "burst", default: "Requests")}
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={@input_class}
            />
          </div>
        </div>
        <div>
          <label for={"#{@prefix}-key"} class={label_class()}>Key</label>
          <.suggest_input
            id={"#{@prefix}-key"}
            name={"#{@prefix}-key"}
            value={text(@values["key"])}
            mode="template"
            suggestions={@template_suggestions}
            {ByMatch.field(@by_match, "key", default: "${caller.key}")}
            maxlength="256"
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            class={[@input_class, "font-mono"]}
          />
          <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            {key_hint()}
          </p>
        </div>
      </div>
    </div>
    """
  end

  defp key_hint,
    do:
      "What is counted apart, a template: ${caller.key}, ${client_ip}, ${var.name}. A key that resolves empty is one key every such request shares."

  defp label_class, do: "block text-xs font-medium text-gray-700 dark:text-gray-300"
end
