defmodule Alternera.Plugins.Throttle.Editor do
  @moduledoc """
  Editor for a Throttle step that opens the rest of the exchange in Before
  (`Alternera.Plugins.Throttle`, whose `editor/0` names it), on the
  editor base (`use Alternera.Plugin.Editor`). Its fields are the
  plugin's schema (`Throttle.settings_schema/0`), which a Throttle
  container's are too, drawn by the default editor's `Default.field/1`
  with each error at its field, save for two:

    * Name, a text input that suggests the names steps and containers of
      its kind use across the tenant (`shared_names`,
      `Plugin.Editor.shared_name_suggestions/1`), since the same name
      shares a gate;
    * On refusal (`on_refusal`), the step's own setting, which the call
      adapter checks and no schema field holds: a segmented Fail / Skip to
      After whose Fail, the default, leaves the key out, so a step never
      touched there keeps the settings it had.

  The errors are the host's `setting_errors` after a refused save, else
  the plugin's own (`Alternera.Plugin.Settings.errors/2`) over the
  settings as they are typed, so a field says what the save would refuse
  before it is saved.

  The Circuit breaker step's editor is built the same way in its own
  package; what the two share is written out in each, by decision, so
  neither package depends on the other.
  """
  use Alternera.Plugin.Editor

  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Editor.Default
  alias Alternera.Plugin.Editor.RowErrors
  alias Alternera.Plugin.Settings
  alias Alternera.Plugins.Throttle

  @impl true
  def update(assigns, socket) do
    socket = update_props(socket, assigns)
    {:ok, assign(socket, schema: Throttle.settings_schema(), outputs: [])}
  end

  # A field's input (`Default.field/1`, Name's too): its value, as typed.
  @impl true
  def handle_event("change", params, socket) do
    case Default.handle_field_event("change", params, socket.assigns) do
      {:ok, settings} -> {:noreply, put_settings(socket, settings)}
      :error -> {:noreply, socket}
    end
  end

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
        Logger.warning("Throttle.Editor ignored on_refusal #{inspect(value)}")
        {:noreply, socket}
    end
  end

  # `"skip_to_after"` when set so, else `"fail"`, the default (a value the
  # save refuses reads as the default).
  defp on_refusal(%{"on_refusal" => "skip_to_after"}), do: "skip_to_after"
  defp on_refusal(_settings), do: "fail"

  # The host's keyed errors after a refused save, else the plugin's own
  # over the settings as typed.
  defp keyed([_ | _] = setting_errors, _settings), do: setting_errors
  defp keyed(_none, settings), do: Settings.errors(Throttle, settings)

  @impl true
  def render(assigns) do
    keyed = keyed(assigns.setting_errors, assigns.settings)
    [name | numbers] = assigns.schema
    name_error = RowErrors.at(keyed, ["name"])

    assigns =
      assign(assigns,
        keyed: keyed,
        name_field: name,
        numbers: numbers,
        name_error: name_error && RowErrors.field_text(name_error),
        on_refusal: on_refusal(assigns.settings),
        problems: unplaced(keyed) ++ on_refusal_errors(assigns.settings)
      )

    ~H"""
    <div id={@id} data-step-editor="throttle" class="group/code">
      <.section_toggle id={@id}>Configuration</.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p id={"#{@prefix}-guard-help"} class="text-xs text-gray-500 dark:text-gray-300">
          Waits here for a turn and holds it for the rest of the exchange, until its Close in After gives it back: at most Calls per Period, at most Max at a time, or both. No turn within Max wait fails the step throttled (429). Steps and containers with the same Name share their turns across the tenant's pipelines.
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
               gate, so the names in use are offered. --%>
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

  # The errors no field shows: the settings' own (not an object) and the
  # rules' that land on none of the fields.
  defp unplaced(keyed) do
    keys = Enum.map(Throttle.settings_schema(), & &1.key)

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
      "Answers #{Throttle.exchange_opener().refusal_status} with Retry-After and skips to After: " <>
        "the Implementation and the After steps above the Close are skipped, the steps below it run on the answer."

  defp on_refusal_help(_fail),
    do:
      "Raises throttled: a Try or On error can answer, else the client gets 429 with Retry-After."
end
