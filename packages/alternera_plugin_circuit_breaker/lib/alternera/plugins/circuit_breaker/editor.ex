defmodule Alternera.Plugins.CircuitBreaker.Editor do
  @moduledoc """
  Editor for a Circuit breaker step that opens the rest of the exchange in
  Before (`Alternera.Plugins.CircuitBreaker`, whose `editor/0` names
  it), on the editor base (`use Alternera.Plugin.Editor`). Its fields are
  the plugin's schema (`CircuitBreaker.settings_schema/0`), which a
  Circuit breaker container's are too: the numbers drawn by the default
  editor's `Default.field/1`, each blank at its default (the
  placeholder) with its error under it, and three of its own:

    * Name, a text input that suggests the names steps and containers of
      its kind use across the tenant (`shared_names`,
      `Plugin.Editor.shared_name_suggestions/1`), since the same name
      shares a circuit;
    * Counts as a failure (`on`), one checkbox per outcome
      (`Gate.failure_kinds/0`), at least one kept;
    * On refusal (`on_refusal`), the step's own setting, which the call
      adapter checks and no schema field holds: a segmented Fail / Skip to
      After whose Fail, the default, leaves the key out, so a step never
      touched there keeps the settings it had.

  The errors are the host's `setting_errors` after a refused save, else
  the plugin's own (`Alternera.Plugin.Settings.errors/2`) over the
  settings as they are typed.

  The Throttle step's editor is built the same way in its own package; what
  the two share is written out in each, by decision, so neither package
  depends on the other.
  """
  use Alternera.Plugin.Editor

  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Editor.Default
  alias Alternera.Plugin.Editor.RowErrors
  alias Alternera.Plugin.Settings
  alias Alternera.Plugins.CircuitBreaker
  alias Alternera.Plugins.CircuitBreaker.Gate

  @failure_labels %{
    "5xx" => "5xx response",
    "4xx" => "4xx response",
    "connection" => "Connection failed",
    "timeout" => "Timeout",
    "unavailable" => "Unavailable",
    "tls" => "TLS failure"
  }

  # The fields `Default.field/1` draws; Name and `on` are drawn here.
  @numbers ~w(failures open_ms trial_calls)

  @impl true
  def update(assigns, socket) do
    socket = update_props(socket, assigns)
    {:ok, assign(socket, schema: CircuitBreaker.settings_schema(), outputs: [])}
  end

  # An outcome checkbox (`<prefix>-guard-on[<outcome>]`, a hidden "false"
  # before the checkbox's "true"): none left keeps the one there was.
  @impl true
  def handle_event("change", %{"_target" => [name, outcome]} = params, socket)
      when name != "" do
    settings = socket.assigns.settings
    value = get_in(params, [name, outcome])

    if name == socket.assigns.prefix <> "-guard-on" and value in ["true", "false"] and
         outcome in Gate.failure_kinds() do
      counted = failures_counted(settings["on"])
      counted = if value == "true", do: [outcome | counted], else: counted -- [outcome]
      on = Enum.filter(Gate.failure_kinds(), &(&1 in counted))

      {:noreply,
       put_settings(socket, if(on == [], do: settings, else: Map.put(settings, "on", on)))}
    else
      field_change(socket, params)
    end
  end

  def handle_event("change", params, socket), do: field_change(socket, params)

  # On refusal: "fail", the default, is left out of the settings. The
  # choice comes as `choice`: a browser sends a button's own `value`
  # attribute (empty here) as `value`, over a `phx-value-value`.
  def handle_event("on_refusal", %{"choice" => value}, socket) do
    settings = socket.assigns.settings

    cond do
      value == "fail" ->
        {:noreply, put_settings(socket, Map.delete(settings, "on_refusal"))}

      value in CallAdapter.on_refusal_values() ->
        {:noreply, put_settings(socket, Map.put(settings, "on_refusal", value))}

      true ->
        Logger.warning("CircuitBreaker.Editor ignored on_refusal #{inspect(value)}")
        {:noreply, socket}
    end
  end

  # A field `Default.field/1` draws, or Name: its value, as typed.
  defp field_change(socket, params) do
    case Default.handle_field_event("change", params, socket.assigns) do
      {:ok, settings} ->
        {:noreply, put_settings(socket, settings)}

      :error ->
        Logger.warning("CircuitBreaker.Editor ignored a change of #{inspect(params["_target"])}")
        {:noreply, socket}
    end
  end

  defp failure_options,
    do: Enum.map(Gate.failure_kinds(), &{&1, Map.fetch!(@failure_labels, &1)})

  defp failures_counted([_ | _] = on), do: on
  defp failures_counted(_none), do: Gate.default_failures()

  # `"skip_to_after"` when set so, else `"fail"`, the default (a value the
  # save refuses reads as the default).
  defp on_refusal(%{"on_refusal" => "skip_to_after"}), do: "skip_to_after"
  defp on_refusal(_settings), do: "fail"

  # The host's keyed errors after a refused save, else the plugin's own
  # over the settings as typed.
  defp keyed([_ | _] = setting_errors, _settings), do: setting_errors
  defp keyed(_none, settings), do: Settings.errors(CircuitBreaker, settings)

  defp error_text(keyed, key) do
    case RowErrors.at(keyed, [key]) do
      nil -> nil
      error -> RowErrors.field_text(error)
    end
  end

  @impl true
  def render(assigns) do
    keyed = keyed(assigns.setting_errors, assigns.settings)

    assigns =
      assign(assigns,
        keyed: keyed,
        name_field: Enum.find(assigns.schema, &(&1.key == "name")),
        numbers: Enum.filter(assigns.schema, &(&1.key in @numbers)),
        name_error: error_text(keyed, "name"),
        on_error: error_text(keyed, "on"),
        counted: failures_counted(assigns.settings["on"]),
        on_refusal: on_refusal(assigns.settings),
        problems: unplaced(keyed) ++ on_refusal_errors(assigns.settings)
      )

    ~H"""
    <div id={@id} data-step-editor="circuit_breaker" class="group/code">
      <.section_toggle id={@id}>Configuration</.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p id={"#{@prefix}-guard-help"} class="text-xs text-gray-500 dark:text-gray-300">
          Refuses the exchange here (circuit_open, 503) while the circuit is open; its Close in After counts the response status. After Failures failed exchanges in a row the circuit opens for Open for, then Trial calls go through. Steps and containers with the same Name share one circuit across the tenant's pipelines.
        </p>
        <ul
          :if={@problems != []}
          id={"#{@prefix}-guard-problems"}
          role="alert"
          class="list-disc pl-5 text-xs text-red-600 dark:text-red-400"
        >
          <li :for={problem <- @problems}>{problem}</li>
        </ul>
        <div id={"#{@prefix}-guard-settings"} class="grid grid-cols-1 md:grid-cols-4 gap-3">
          <%!-- Name: steps and containers that give the same one share a
               circuit, so the names in use are offered. --%>
          <div class="space-y-1">
            <label
              for={"#{@prefix}-f-name"}
              class="block text-xs font-medium text-gray-700 dark:text-gray-300"
            >
              {Default.label(@name_field)}
            </label>
            <.suggest_input
              id={"#{@prefix}-f-name"}
              name={"#{@prefix}-f[name]"}
              value={@settings["name"]}
              suggestions={shared_name_suggestions(@shared_names)}
              placeholder="its own"
              spellcheck="false"
              phx-change="change"
              phx-target={@myself}
              phx-debounce="300"
              disabled={@read_only}
              aria-invalid={@name_error && "true"}
              class={["alternera-input-xs w-full font-mono", @name_error && "alternera-input-error"]}
            />
            <p
              :if={@name_error}
              id={"#{@prefix}-f-name-error"}
              role="alert"
              class="text-xs font-medium text-red-700 dark:text-red-300"
            >
              {@name_error}
            </p>
          </div>
          <Default.field
            :for={field <- @numbers}
            field={field}
            path={[field.key]}
            settings={@settings}
            prefix={@prefix}
            setting_errors={@keyed}
            read_only={@read_only}
            target={@myself}
          />
          <fieldset id={"#{@prefix}-guard-on"} class="md:col-span-4">
            <legend class="block text-xs font-medium text-gray-600 dark:text-gray-300">
              Counts as a failure
            </legend>
            <div class="mt-1 flex flex-wrap items-center gap-4">
              <label
                :for={{outcome, outcome_label} <- failure_options()}
                class="inline-flex items-center gap-1 text-xs text-gray-700 dark:text-gray-300"
              >
                <input type="hidden" name={"#{@prefix}-guard-on[#{outcome}]"} value="false" />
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
            <p
              :if={@on_error}
              id={"#{@prefix}-guard-on-error"}
              role="alert"
              class="mt-1 text-xs font-medium text-red-700 dark:text-red-300"
            >
              {@on_error}
            </p>
          </fieldset>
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
            {on_refusal_help(@on_refusal)}
          </p>
        </div>
      </div>
    </div>
    """
  end

  # The errors no field shows: the settings' own (not an object).
  defp unplaced(keyed) do
    keys = Enum.map(CircuitBreaker.settings_schema(), & &1.key)

    for %{key: key, message: message} <- keyed,
        not match?([first | _] when is_binary(first), key) or hd(key) not in keys,
        do: message
  end

  # A stored value the save refuses (`Plugin.CallAdapter.init/2`), said here.
  defp on_refusal_errors(%{"on_refusal" => value}) do
    if value in CallAdapter.on_refusal_values(),
      do: [],
      else: [
        "On refusal is #{Enum.map_join(CallAdapter.on_refusal_values(), " or ", &inspect/1)}"
      ]
  end

  defp on_refusal_errors(_settings), do: []

  # What On refusal does, with the status the plugin says it refuses with
  # (`exchange_opener/0`).
  defp on_refusal_help("skip_to_after"),
    do:
      "Answers #{CircuitBreaker.exchange_opener().refusal_status} with Retry-After and skips to After: " <>
        "the Implementation and the After steps above the Close are skipped, the steps below it run on the answer."

  defp on_refusal_help(_fail),
    do:
      "Raises circuit_open: a Try or On error can answer, else the client gets 503 with Retry-After."
end
