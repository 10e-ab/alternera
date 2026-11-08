defmodule AlterneraProxyWeb.PipelinesLive.Plugins.AssertCallerEditor do
  @moduledoc """
  Editor for an Assert caller step's settings
  (`AlterneraProxy.Plugins.AssertCaller`), mounted by the pipeline editor
  once per step: **Audience** (required: the token's `aud`, what the
  upstream calls itself), **Lifetime** (seconds, 5..3600, 60 when blank),
  **Header** (`Alternera-Caller` when blank; it suggests the common
  request headers the step may write, `AssertCaller.reserved_header?/1`
  leaving out the rest) and **Anonymous caller**, a
  segmented Fail / Skip.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings`, `errors`, `read_only` and `notify` (it ignores the others).
  Every text field reports as it is typed (`change`, `_target` naming it)
  and is kept as typed: a lifetime that is not a number, or a header that
  is not a header name, is refused by the plugin's `init/1` on save. Blank
  fields, and Anonymous caller on Fail (the default), are left out of the
  settings, which go to the pipeline editor with
  `PipelinesLive.Editor.notify_step_settings_changed/2`.
  """
  use AlterneraProxyWeb, :live_component
  require Logger

  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Plugin.Editor.HeaderSuggestions
  alias AlterneraProxy.Plugins.AssertCaller
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepFields

  @fields %{
    "audience" => "audience",
    "lifetime" => "lifetime_seconds",
    "header" => "header"
  }

  @keys ~w(audience lifetime_seconds header anonymous)

  @anonymous_options [{"fail", "Fail"}, {"skip", "Skip"}]
  @anonymous_values Enum.map(@anonymous_options, &elem(&1, 0))

  @input_class "alternera-input-sm w-full"

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:errors, fn -> [] end)
     |> assign_new(:read_only, fn -> false end)
     |> assign_new(:editing_in, fn -> nil end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "AssertCallerEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    suffix = String.replace_prefix(name, socket.assigns.prefix <> "-", "")

    case Map.fetch(@fields, suffix) do
      {:ok, key} ->
        put_settings(
          socket,
          put(settings(socket.assigns.settings), key, Map.fetch!(params, name))
        )

      :error ->
        Logger.warning("AssertCallerEditor ignored a change of #{name}")
        {:noreply, socket}
    end
  end

  def handle_event("set_anonymous", %{"anonymous" => value}, socket)
      when value in @anonymous_values do
    settings = settings(socket.assigns.settings)

    settings =
      if value == "fail",
        do: Map.delete(settings, "anonymous"),
        else: Map.put(settings, "anonymous", value)

    put_settings(socket, settings)
  end

  def handle_event(event, params, socket) do
    Logger.warning("AssertCallerEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  defp put_settings(socket, settings) do
    if settings == settings(socket.assigns.settings) do
      {:noreply, socket}
    else
      Editor.notify_step_settings_changed(socket.assigns, settings)
      {:noreply, assign(socket, :settings, settings)}
    end
  end

  defp put(settings, key, value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        Map.delete(settings, key)

      key == "lifetime_seconds" ->
        case Integer.parse(trimmed) do
          {seconds, ""} -> Map.put(settings, key, seconds)
          _ -> Map.put(settings, key, trimmed)
        end

      true ->
        Map.put(settings, key, trimmed)
    end
  end

  defp put(settings, _key, _value), do: settings

  defp settings(settings) when is_map(settings) do
    settings
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.take(@keys)
  end

  defp settings(_settings), do: %{}

  # The common request headers, less those the step refuses.
  defp header_names do
    :request
    |> HeaderSuggestions.names()
    |> Enum.reject(&AssertCaller.reserved_header?(&1.value))
    |> Jason.encode!()
  end

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: value
  defp text(value), do: to_string(value)

  defp anonymous(%{"anonymous" => "skip"}), do: "skip"
  defp anonymous(_values), do: "fail"

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        values: settings(assigns.settings),
        input_class: @input_class,
        header_names: header_names(),
        anonymous_options: @anonymous_options
      )

    ~H"""
    <div id={@id} data-step-editor="assert_caller" class="group/code">
      <StepFields.section_toggle id={@id} editing={@editing_in}>
        Configuration
      </StepFields.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Adds a short-lived token the tenant signs, naming the signed-in caller, for the upstream to check against the tenant's key set. A header of the same name the client sent is replaced.
        </p>
        <div>
          <label for={"#{@prefix}-audience"} class={label_class()}>Audience</label>
          <input
            type="text"
            id={"#{@prefix}-audience"}
            name={"#{@prefix}-audience"}
            value={text(@values["audience"])}
            placeholder="orders-service"
            required
            maxlength="500"
            autocomplete="off"
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            class={[@input_class, "font-mono"]}
          />
          <p class={help_class()}>
            What the upstream calls itself: the token's aud, which it checks.
          </p>
        </div>
        <div class="grid grid-cols-1 sm:grid-cols-2 gap-3">
          <div>
            <label for={"#{@prefix}-lifetime"} class={label_class()}>Lifetime (seconds)</label>
            <input
              type="number"
              id={"#{@prefix}-lifetime"}
              name={"#{@prefix}-lifetime"}
              value={text(@values["lifetime_seconds"])}
              min="5"
              max="3600"
              placeholder="60"
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={@input_class}
            />
            <p class={help_class()}>5 to 3600; 60 when left empty.</p>
          </div>
          <div>
            <label for={"#{@prefix}-header"} class={label_class()}>Header</label>
            <.suggest_input
              id={"#{@prefix}-header"}
              name={"#{@prefix}-header"}
              value={text(@values["header"])}
              suggestions={@header_names}
              placeholder="Alternera-Caller"
              spellcheck="false"
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={[@input_class, "font-mono"]}
            />
          </div>
        </div>
        <div>
          <span id={"#{@prefix}-anonymous-label"} class={label_class()}>Anonymous caller</span>
          <div
            id={"#{@prefix}-anonymous"}
            class="alternera-segmented mt-1"
            role="radiogroup"
            aria-labelledby={"#{@prefix}-anonymous-label"}
          >
            <button
              :for={{value, label} <- @anonymous_options}
              type="button"
              id={"#{@prefix}-anonymous-#{value}"}
              role="radio"
              aria-checked={to_string(anonymous(@values) == value)}
              disabled={@read_only}
              phx-click="set_anonymous"
              phx-value-anonymous={value}
              phx-target={@myself}
              class="alternera-segment px-3"
            >
              {label}
            </button>
          </div>
          <p id={"#{@prefix}-anonymous-help"} class={help_class()}>
            {anonymous_help(anonymous(@values))}
          </p>
        </div>
      </div>
    </div>
    """
  end

  defp anonymous_help("skip"),
    do: "A request with no signed-in caller goes on without the header."

  defp anonymous_help(_fail),
    do: "A request with no signed-in caller fails the step with unauthenticated (401)."

  defp label_class, do: "block text-xs font-medium text-gray-700 dark:text-gray-300"

  defp help_class, do: "mt-1 text-xs text-gray-500 dark:text-gray-300"
end
