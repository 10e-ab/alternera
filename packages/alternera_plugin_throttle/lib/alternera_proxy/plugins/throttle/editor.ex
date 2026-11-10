defmodule AlterneraProxy.Plugins.Throttle.Editor do
  @moduledoc """
  Editor for a Throttle step that opens the rest of the exchange in Before
  (`AlterneraProxy.Plugins.Throttle`, whose `editor/0` names it), on the
  editor contract (`AlterneraProxy.Plugin.Editor`). Its settings are a
  Throttle container's, and so are its fields: the ones the container's
  panel shows, with the same labels (`fields/0`), each blank at its default
  (the placeholder), and what is wrong with them as the save would say it
  (`Gate.setting_errors/1`). One setting is the step's own, not a
  container's: On refusal (`on_refusal`), a segmented Fail / Skip to After
  whose Fail, the default, leaves the key out, so a step never touched there
  keeps the settings it had.

  The Circuit breaker step's editor is built the same way in its own
  package; what the two share is written out in each, by decision, so
  neither package depends on the other.

  Of the props (`AlterneraProxy.Plugin.Editor.props/0`) it reads `id`,
  `prefix` (the step's DOM id), `settings`, `read_only`, `shared_names`
  (the names steps and containers of its kind use across the tenant,
  which Name suggests, `Plugin.Editor.shared_name_suggestions/1`) and,
  through the
  notify, `node_key` and `notify`. A number is kept as an integer when it is
  one, as typed otherwise, so the save refuses it by name; a blank field is
  left out (`Plugin.Editor.put_number/3`, `put_text/3`). The settings go to
  the pipeline editor with
  `AlterneraProxy.Plugin.Editor.notify_step_settings_changed/2`.
  """
  use Phoenix.LiveComponent
  require Logger

  import AlterneraProxy.Plugin.Editor,
    only: [
      notify_step_settings_changed: 2,
      put_number: 3,
      put_text: 3,
      section_toggle: 1,
      shared_name_suggestions: 1
    ]

  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugins.Throttle
  alias AlterneraProxy.Plugins.Throttle.Gate

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:read_only, fn -> false end)
     |> assign_new(:shared_names, fn -> [] end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "Throttle.Editor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  # A setting's input (`<prefix>-guard-<field>`): its value, as typed.
  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    field = String.replace_prefix(name, socket.assigns.prefix <> "-guard-", "")
    settings = settings(socket.assigns.settings)

    case {Map.fetch!(params, name), List.keyfind(fields(), field, 0)} do
      {value, {"name", _label, :text}} when is_binary(value) ->
        changed(socket, settings, put_text(settings, field, value))

      {value, {_field, _label, :number}} when is_binary(value) ->
        changed(socket, settings, put_number(settings, field, value))

      {value, _field} ->
        Logger.warning("Throttle.Editor ignored #{name} = #{inspect(value)}")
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

      value in CallAdapter.on_refusal_values() ->
        changed(socket, settings, Map.put(settings, "on_refusal", value))

      true ->
        Logger.warning("Throttle.Editor ignored on_refusal #{inspect(value)}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("Throttle.Editor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  defp changed(socket, settings, settings), do: {:noreply, socket}

  defp changed(socket, _settings, changed) do
    notify_step_settings_changed(socket.assigns, changed)
    {:noreply, assign(socket, :settings, changed)}
  end

  # The settings a field edits, in order, as `{field, label, input}`, with
  # the labels the container's panel gives them.
  defp fields,
    do: [
      {"name", "Name", :text},
      {"calls", "Calls", :number},
      {"per_ms", "Period (ms)", :number},
      {"max_concurrent", "Max at a time", :number},
      {"max_wait_ms", "Max wait (ms)", :number}
    ]

  defp placeholder("name"), do: "its own"

  defp placeholder(field) do
    case Gate.default(field) do
      nil -> "none"
      value -> to_string(value)
    end
  end

  defp range(field) do
    range = Gate.limit(field)
    {Integer.to_string(range.first), Integer.to_string(range.last)}
  end

  # `"skip_to_after"` when set so, else `"fail"`, the default (a value the
  # save refuses reads as the default).
  defp on_refusal(%{"on_refusal" => "skip_to_after"}), do: "skip_to_after"
  defp on_refusal(_settings), do: "fail"

  defp settings(settings) when is_map(settings),
    do: Map.new(settings, fn {key, value} -> {to_string(key), value} end)

  defp settings(_settings), do: %{}

  defp text(nil), do: ""
  defp text(value), do: to_string(value)

  @impl true
  def render(assigns) do
    settings = settings(assigns.settings)

    assigns =
      assign(assigns,
        values: settings,
        fields: fields(),
        on_refusal: on_refusal(settings),
        problems:
          Enum.map(Gate.setting_errors(settings) ++ on_refusal_errors(settings), &labelled/1)
      )

    ~H"""
    <div id={@id} data-step-editor="throttle" class="group/code">
      <.section_toggle id={@id}>Configuration</.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p id={"#{@prefix}-guard-help"} class="text-xs text-gray-500 dark:text-gray-300">
          Waits here for a turn and holds it for the rest of the exchange, until its Close in After gives it back: at most Calls per Period, at most Max at a time, or both. No turn within Max wait fails the step throttled (429). Steps and containers with the same Name share their turns across the tenant's pipelines.
        </p>
        <div id={"#{@prefix}-guard-settings"} class="grid grid-cols-1 md:grid-cols-4 gap-3">
          <div :for={{field, label, input} <- @fields}>
            <label
              for={"#{@prefix}-guard-#{field}"}
              class="block text-xs font-medium text-gray-600 dark:text-gray-300"
            >
              {label}
            </label>
            <%!-- The one text field is Name: steps and containers that give the
                 same one share a gate, so the names in use are offered. --%>
            <.suggest_input
              :if={input == :text}
              id={"#{@prefix}-guard-#{field}"}
              name={"#{@prefix}-guard-#{field}"}
              value={text(@values[field])}
              suggestions={shared_name_suggestions(@shared_names)}
              placeholder={placeholder(field)}
              spellcheck="false"
              phx-change="change"
              phx-target={@myself}
              phx-debounce="300"
              disabled={@read_only}
              class="alternera-input-sm w-full font-mono"
              wrapper_class="mt-1"
            />
            <input
              :if={input == :number}
              type="number"
              id={"#{@prefix}-guard-#{field}"}
              name={"#{@prefix}-guard-#{field}"}
              value={text(@values[field])}
              placeholder={placeholder(field)}
              min={elem(range(field), 0)}
              max={elem(range(field), 1)}
              autocomplete="off"
              spellcheck="false"
              phx-change="change"
              phx-target={@myself}
              phx-debounce="300"
              disabled={@read_only}
              class="alternera-input-sm mt-1 w-full"
            />
          </div>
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

  # A stored value the save refuses (`Throttle.init/1`), said here.
  defp on_refusal_errors(%{"on_refusal" => value}) do
    if value in CallAdapter.on_refusal_values(),
      do: [],
      else: [
        "on_refusal is #{Enum.map_join(CallAdapter.on_refusal_values(), " or ", &inspect/1)}"
      ]
  end

  defp on_refusal_errors(_settings), do: []

  # `Gate` names settings by their keys, as the API and the YAML write
  # them; here they read as the fields above are labelled.
  defp labelled(message) do
    fields()
    |> Enum.reduce(message, fn {field, label, _input}, message ->
      String.replace(message, ~r/\b#{field}\b/, label)
    end)
    |> String.replace(~r/\Aon_refusal\b/, "On refusal")
    |> then(fn message ->
      String.upcase(String.first(message)) <> String.slice(message, 1..-1//1)
    end)
  end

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
