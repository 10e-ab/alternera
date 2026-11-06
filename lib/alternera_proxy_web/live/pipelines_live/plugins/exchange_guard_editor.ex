defmodule AlterneraProxyWeb.PipelinesLive.Plugins.ExchangeGuardEditor do
  @moduledoc """
  Editor for a Throttle or Circuit breaker step that opens the rest of the
  exchange in Before (`AlterneraProxy.Plugins.Throttle`,
  `AlterneraProxy.Plugins.CircuitBreaker`, `{:builtin, :exchange_guard}`).
  Its settings are a Throttle or Circuit breaker container's, and so are
  its fields: the ones the container's panels show (`GuardText.fields/1`),
  each blank at its default (the placeholder), a breaker's outcomes as
  checkboxes, and what is wrong with them as the save would say it
  (`Pipelines.Guards.setting_errors/2`). One setting is the step's own,
  not a container's: On refusal (`on_refusal`, `Plugins.ExchangeGuard`), a
  segmented Fail / Skip to After whose Fail, the default, leaves the key
  out, so a step never touched there keeps the settings it had.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id),
  `plugin` (which of the two), `settings`, `read_only` and `notify` (it
  ignores the others). A number is kept as an integer when it is one, as
  typed otherwise, so the save refuses it by name; a blank field is left
  out. The settings go to the pipeline editor with
  `PipelinesLive.Editor.notify_step_settings_changed/2`.
  """
  use AlterneraProxyWeb, :live_component
  require Logger

  alias AlterneraProxy.Pipelines.Guards
  alias AlterneraProxy.Plugins.ExchangeGuard
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepFields
  alias AlterneraProxyWeb.PipelinesLive.ExchangePairs
  alias AlterneraProxyWeb.PipelinesLive.GuardText

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:read_only, fn -> false end)
     |> assign_new(:editing_in, fn -> nil end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "ExchangeGuardEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  # A setting's input (`<prefix>-guard-<field>`): its value, as typed.
  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    field = String.replace_prefix(name, socket.assigns.prefix <> "-guard-", "")
    settings = settings(socket.assigns.settings)

    case Map.fetch!(params, name) do
      value when is_binary(value) ->
        if field in text_fields(kind(socket.assigns)) do
          changed(socket, settings, put(settings, field, value))
        else
          Logger.warning("ExchangeGuardEditor ignored a change of #{name}")
          {:noreply, socket}
        end

      other ->
        Logger.warning("ExchangeGuardEditor ignored #{name} = #{inspect(other)}")
        {:noreply, socket}
    end
  end

  # A breaker's outcome checkbox (`<prefix>-guard-on[<outcome>]`, a hidden
  # "false" before the checkbox's "true"): none left keeps the one there was.
  def handle_event("change", %{"_target" => [name, outcome]} = params, socket) do
    settings = settings(socket.assigns.settings)
    value = get_in(params, [name, outcome])

    if name == socket.assigns.prefix <> "-guard-on" and value in ["true", "false"] and
         outcome in Guards.failure_kinds() do
      counted = GuardText.failures_counted(settings["on"])
      counted = if value == "true", do: [outcome | counted], else: counted -- [outcome]
      on = Enum.filter(Guards.failure_kinds(), &(&1 in counted))
      changed(socket, settings, if(on == [], do: settings, else: Map.put(settings, "on", on)))
    else
      Logger.warning("ExchangeGuardEditor ignored an outcome #{inspect({name, outcome, value})}")
      {:noreply, socket}
    end
  end

  # On refusal: "fail", the default, is left out of the settings. The
  # choice comes as `choice`: a browser sends a button's own `value`
  # attribute (empty here) as `value`, over a `phx-value-value`.
  def handle_event("on_refusal", %{"choice" => value}, socket) do
    settings = settings(socket.assigns.settings)

    cond do
      value == "fail" ->
        changed(socket, settings, Map.delete(settings, "on_refusal"))

      value in ExchangeGuard.on_refusal_values() ->
        changed(socket, settings, Map.put(settings, "on_refusal", value))

      true ->
        Logger.warning("ExchangeGuardEditor ignored on_refusal #{inspect(value)}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("ExchangeGuardEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  defp changed(socket, settings, settings), do: {:noreply, socket}

  defp changed(socket, _settings, changed) do
    Editor.notify_step_settings_changed(socket.assigns, changed)
    {:noreply, assign(socket, :settings, changed)}
  end

  defp kind(assigns), do: GuardText.kind(assigns[:plugin]) || :throttle

  defp text_fields(kind),
    do: for({field, _label, input} <- GuardText.fields(kind), input != :failures, do: field)

  defp put(settings, "name", value) do
    case String.trim(value) do
      "" -> Map.delete(settings, "name")
      name -> Map.put(settings, "name", name)
    end
  end

  defp put(settings, field, value) do
    case String.trim(value) do
      "" ->
        Map.delete(settings, field)

      typed ->
        case Integer.parse(typed) do
          {number, ""} -> Map.put(settings, field, number)
          _not_a_number -> Map.put(settings, field, typed)
        end
    end
  end

  defp settings(settings) when is_map(settings),
    do: Map.new(settings, fn {key, value} -> {to_string(key), value} end)

  defp settings(_settings), do: %{}

  defp text(nil), do: ""
  defp text(value), do: to_string(value)

  @impl true
  def render(assigns) do
    kind = kind(assigns)
    settings = settings(assigns.settings)

    assigns =
      assign(assigns,
        kind: kind,
        values: settings,
        fields: GuardText.fields(kind),
        counted: GuardText.failures_counted(settings["on"]),
        on_refusal: ExchangePairs.on_refusal(settings),
        problems:
          Enum.map(
            Guards.setting_errors(kind, settings) ++ on_refusal_errors(settings),
            &labelled(kind, &1)
          )
      )

    ~H"""
    <div id={@id} data-step-editor="exchange_guard" class="group/code">
      <StepFields.section_toggle id={@id} editing={@editing_in}>
        Configuration
      </StepFields.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p id={"#{@prefix}-guard-help"} class="text-xs text-gray-500 dark:text-gray-300">
          {help(@kind)}
        </p>
        <div id={"#{@prefix}-guard-settings"} class="grid grid-cols-1 md:grid-cols-4 gap-3">
          <%= for {field, label, input} <- @fields do %>
            <%= case input do %>
              <% :failures -> %>
                <fieldset id={"#{@prefix}-guard-#{field}"} class="md:col-span-4">
                  <legend class="block text-xs font-medium text-gray-600 dark:text-gray-300">
                    {label}
                  </legend>
                  <div class="mt-1 flex flex-wrap items-center gap-4">
                    <label
                      :for={{outcome, outcome_label} <- GuardText.failure_options()}
                      class="inline-flex items-center gap-1 text-xs text-gray-700 dark:text-gray-300"
                    >
                      <input
                        type="hidden"
                        name={"#{@prefix}-guard-on[#{outcome}]"}
                        value="false"
                      />
                      <input
                        type="checkbox"
                        id={"#{@prefix}-guard-on-#{outcome}"}
                        name={"#{@prefix}-guard-on[#{outcome}]"}
                        phx-change="change"
                        phx-target={@myself}
                        value="true"
                        checked={outcome in @counted}
                        disabled={@read_only or @counted == [outcome]}
                        title={@counted == [outcome] && "A breaker counts at least one outcome"}
                        class="alternera-check"
                      /> {outcome_label}
                    </label>
                  </div>
                </fieldset>
              <% input -> %>
                <div>
                  <label
                    for={"#{@prefix}-guard-#{field}"}
                    class="block text-xs font-medium text-gray-600 dark:text-gray-300"
                  >
                    {label}
                  </label>
                  <input
                    type={if input == :number, do: "number", else: "text"}
                    id={"#{@prefix}-guard-#{field}"}
                    name={"#{@prefix}-guard-#{field}"}
                    value={text(@values[field])}
                    placeholder={GuardText.placeholder(@kind, field)}
                    min={input == :number && elem(GuardText.range(field), 0)}
                    max={input == :number && elem(GuardText.range(field), 1)}
                    autocomplete="off"
                    spellcheck="false"
                    phx-change="change"
                    phx-target={@myself}
                    phx-debounce="300"
                    disabled={@read_only}
                    class={["alternera-input-sm mt-1 w-full", input == :text && "font-mono"]}
                  />
                </div>
            <% end %>
          <% end %>
        </div>
        <div id={"#{@prefix}-guard-on_refusal"}>
          <span
            id={"#{@prefix}-guard-on_refusal-label"}
            class="block text-xs font-medium text-gray-600 dark:text-gray-300"
          >
            On refusal
          </span>
          <div
            class="alternera-segmented mt-1"
            role="radiogroup"
            aria-labelledby={"#{@prefix}-guard-on_refusal-label"}
          >
            <button
              :for={{value, label} <- [{"fail", "Fail"}, {"skip_to_after", "Skip to After"}]}
              type="button"
              id={"#{@prefix}-guard-on_refusal-#{value}"}
              role="radio"
              aria-checked={to_string(@on_refusal == value)}
              phx-click="on_refusal"
              phx-value-choice={value}
              phx-target={@myself}
              disabled={@read_only}
              class="alternera-segment px-3"
            >
              {label}
            </button>
          </div>
          <p
            id={"#{@prefix}-guard-on_refusal-help"}
            class="mt-1 text-xs text-gray-500 dark:text-gray-300"
          >
            {on_refusal_help(@kind, @on_refusal)}
          </p>
        </div>
        <ul
          :if={@problems != []}
          id={"#{@prefix}-guard-problems"}
          class="list-disc pl-5 text-xs text-red-600 dark:text-red-400"
        >
          <li :for={problem <- @problems}>{problem}</li>
        </ul>
      </div>
    </div>
    """
  end

  defp help(:throttle),
    do:
      "Waits here for a turn and holds it for the rest of the exchange, until its Close in After gives it back: " <>
        "at most Calls per Period, at most Max at a time, or both. No turn within Max wait fails the step throttled (429). " <>
        "Steps and containers with the same Name share their turns across the tenant's pipelines."

  defp help(:circuit_breaker),
    do:
      "Refuses the exchange here (circuit_open, 503) while the circuit is open; its Close in After counts the response status. " <>
        "After Failures failed exchanges in a row the circuit opens for Open for, then Trial calls go through. " <>
        "Steps and containers with the same Name share one circuit across the tenant's pipelines."

  # A stored value the save refuses (`ExchangeGuard.init/2`), said here.
  defp on_refusal_errors(%{"on_refusal" => value}) do
    if value in ExchangeGuard.on_refusal_values(),
      do: [],
      else: [
        "on_refusal is #{Enum.map_join(ExchangeGuard.on_refusal_values(), " or ", &inspect/1)}"
      ]
  end

  defp on_refusal_errors(_settings), do: []

  # `Guards` names settings by their keys, as the API and the YAML write
  # them; here they read as the fields above are labelled. `on` is left
  # as it is: the word is too common to replace.
  defp labelled(kind, message) do
    GuardText.fields(kind)
    |> Enum.reject(fn {field, _label, _input} -> field == "on" end)
    |> Enum.reduce(message, fn {field, label, _input}, message ->
      String.replace(message, ~r/\b#{field}\b/, label)
    end)
    |> String.replace(~r/\Aon_refusal\b/, "On refusal")
    |> then(fn message ->
      String.upcase(String.first(message)) <> String.slice(message, 1..-1//1)
    end)
  end

  # What On refusal does, for the step's kind.
  defp on_refusal_help(kind, "skip_to_after"),
    do:
      "Answers #{ExchangePairs.refusal_status(to_string(kind))} with Retry-After and skips to After: " <>
        "the Implementation and the After steps above the Close are skipped, the steps below it run on the answer."

  defp on_refusal_help(:circuit_breaker, _fail),
    do:
      "Raises circuit_open: a Try or On error can answer, else the client gets 503 with Retry-After."

  defp on_refusal_help(_throttle, _fail),
    do:
      "Raises throttled: a Try or On error can answer, else the client gets 429 with Retry-After."
end
