defmodule AlterneraProxy.Plugins.ResponseCache.Editor do
  @moduledoc """
  Editor for a Response cache step that opens the rest of the exchange in
  Before (`AlterneraProxy.Plugins.ResponseCache`, whose `editor/0` names
  it), on the editor contract (`AlterneraProxy.Plugin.Editor`). Its
  settings are a response cache container's, and so are its fields,
  mirrored from the container's card in the proxy's editor: Key, Store, TTL, Wait and the
  limits, each blank at its default (the placeholder, or for Key the line
  under it); Skip the lookup
  when (request side) and Keep only when (response side, read at the
  Close) as condition lists (`Plugin.Editor.Conditions`); and the response rules,
  Statuses and the three checkboxes. One setting is the step's own: On
  miss (`on_miss`), a segmented Run on / Fail whose Run on, the default,
  leaves the key out, so a step never touched there keeps the settings it
  had.

  Of the props (`AlterneraProxy.Plugin.Editor.props/0`) it reads `id`,
  `prefix` (the step's DOM id), `settings`, `errors`, `steps_before`,
  `name_hints` (with `steps_before`, the `${…}` references Key suggests,
  `Plugin.Editor.TemplateSuggestions.for_step/1`), `store_names` (which
  Store suggests), `editing_in`, `read_only` and, through the notify, `node_key` and
  `notify`. A number is kept as an integer when it is one, as
  typed otherwise, so the save refuses it by name; a blank field is left
  out. A condition is named in the condition editor's events by its list
  and place (`skip_lookup_when-0`). The settings go to the pipeline editor
  with `AlterneraProxy.Plugin.Editor.notify_step_settings_changed/2`.
  """
  use Phoenix.LiveComponent
  require Logger

  import AlterneraProxy.Plugin.Editor,
    only: [notify_step_settings_changed: 2, put_number: 3, put_text: 3, section_toggle: 1]

  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Plugin.Editor.Conditions
  alias AlterneraProxy.Plugin.Editor.StatusSuggestions
  alias AlterneraProxy.Plugin.Editor.TemplateSuggestions
  alias AlterneraProxy.Plugins.ResponseCache

  @text_fields ~w(key store)
  @number_fields ~w(ttl wait_ms)
  @limit_fields [
    {"max_entries", "Max entries"},
    {"max_value_bytes", "Max value (bytes)"},
    {"max_bytes", "Max total (bytes)"}
  ]
  @limit_keys Enum.map(@limit_fields, &elem(&1, 0))
  @rules [
    {"cache_authorized", "Cache authorized requests"},
    {"allow_set_cookie", "Allow Set-Cookie"},
    {"status_header", "Add X-Cache-Status"}
  ]
  @rule_keys Enum.map(@rules, &elem(&1, 0))
  @condition_lists ~w(skip_lookup_when store_when)

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:read_only, fn -> false end)
     |> assign_new(:errors, fn -> [] end)
     |> assign_new(:steps_before, fn -> [] end)
     |> assign_new(:name_hints, fn -> %{} end)
     |> assign_new(:store_names, fn -> [] end)
     |> assign_new(:editing_in, fn -> nil end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "ResponseCache.Editor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  # A setting's input (`<prefix>-cache-<field>`): its value, as typed.
  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    field = String.replace_prefix(name, socket.assigns.prefix <> "-cache-", "")
    settings = settings(socket.assigns.settings)

    case Map.fetch!(params, name) do
      value when is_binary(value) ->
        change_field(socket, settings, name, field, value)

      other ->
        Logger.warning("ResponseCache.Editor ignored #{name} = #{inspect(other)}")
        {:noreply, socket}
    end
  end

  # On miss: "run", the default, is left out of the settings. The choice
  # comes as `choice`: a browser sends a button's own `value` attribute
  # (empty here) as `value`, over a `phx-value-value`.
  def handle_event("on_miss", %{"choice" => value}, socket) do
    settings = settings(socket.assigns.settings)

    cond do
      value == "run" ->
        changed(socket, settings, Map.delete(settings, "on_miss"))

      value in ResponseCache.on_miss_values() ->
        changed(socket, settings, Map.put(settings, "on_miss", value))

      true ->
        Logger.warning("ResponseCache.Editor ignored on_miss #{inspect(value)}")
        {:noreply, socket}
    end
  end

  # A condition list's picker (`node_condition_type[<list>]`).
  def handle_event(
        "add_node_condition",
        %{"_target" => ["node_condition_type", list], "node_condition_type" => picked},
        socket
      )
      when list in @condition_lists and is_map(picked) do
    type = Map.get(picked, list)

    cond do
      type in [nil, ""] ->
        {:noreply, socket}

      not Enum.any?(types(list), &(elem(&1, 1) == type)) ->
        Logger.warning("ResponseCache.Editor refused a #{inspect(type)} condition in #{list}")
        {:noreply, socket}

      true ->
        settings = settings(socket.assigns.settings)
        conditions = conditions(settings, list) ++ [Conditions.default_condition(type)]
        changed(socket, settings, Map.put(settings, list, conditions))
    end
  end

  def handle_event("remove_condition", %{"key" => key}, socket),
    do: change_condition(socket, key, :remove)

  def handle_event(
        "update_condition",
        %{"key" => key, "field" => field, "value" => value},
        socket
      ),
      do: change_condition(socket, key, &Map.put(&1, field, value))

  def handle_event("update_condition_operator", params, socket) do
    case Enum.find(params, fn {name, _value} -> String.starts_with?(name, "operator_") end) do
      {"operator_" <> key, value} when is_binary(value) ->
        change_condition(socket, key, &Map.put(&1, "operator", value))

      _none ->
        Logger.warning(
          "ResponseCache.Editor ignored update_condition_operator: #{inspect(params)}"
        )

        {:noreply, socket}
    end
  end

  # A field of a variable, step, response status, response header or error
  # condition (`condition[<key>][<field>]`). A step picked anew drops the
  # old step's output and key; a new output drops the key.
  def handle_event(
        "update_condition_field",
        %{"_target" => ["condition", key, field]} = params,
        socket
      )
      when field in ["name", "path", "operator", "value", "key", "id", "output"] do
    case get_in(params, ["condition", key, field]) do
      value when is_binary(value) and field in ["id", "output"] ->
        change_condition(socket, key, fn condition ->
          cond do
            Map.get(condition, field) == value ->
              condition

            field == "id" ->
              condition |> Map.merge(%{"id" => value, "output" => ""}) |> Map.delete("key")

            true ->
              condition |> Map.put("output", value) |> Map.delete("key")
          end
        end)

      value when is_binary(value) ->
        change_condition(socket, key, &Map.put(&1, field, value))

      _other ->
        Logger.warning("ResponseCache.Editor ignored update_condition_field: #{inspect(params)}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("ResponseCache.Editor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # A setting's new value (`handle_event("change", …)`), by the field it is for.
  defp change_field(socket, settings, name, field, value) do
    cond do
      field in @text_fields ->
        changed(socket, settings, put_text(settings, field, value))

      field in @number_fields ->
        changed(socket, settings, put_number(settings, field, value))

      field in @limit_keys ->
        limits = settings |> Map.get("limits") |> map() |> put_number(field, value)
        changed(socket, settings, put_map(settings, "limits", limits))

      field == "statuses" ->
        response = settings |> Map.get("response") |> map() |> put_statuses(value)
        changed(socket, settings, put_map(settings, "response", response))

      field in @rule_keys and value in ["true", "false"] ->
        response = settings |> Map.get("response") |> map()

        response =
          if value == "true",
            do: Map.put(response, field, true),
            else: Map.delete(response, field)

        changed(socket, settings, put_map(settings, "response", response))

      true ->
        Logger.warning("ResponseCache.Editor ignored a change of #{name}")
        {:noreply, socket}
    end
  end

  defp changed(socket, settings, settings), do: {:noreply, socket}

  defp changed(socket, _settings, changed) do
    notify_step_settings_changed(socket.assigns, changed)
    {:noreply, assign(socket, :settings, changed)}
  end

  # A condition by its key, `<list>-<index>`: changed, or removed.
  defp change_condition(socket, key, change) do
    settings = settings(socket.assigns.settings)

    with [list, index] <- String.split(key, "-", parts: 2),
         true <- list in @condition_lists,
         {index, ""} <- Integer.parse(index),
         conditions = conditions(settings, list),
         %{} = condition <- Enum.at(conditions, index) do
      conditions =
        if change == :remove,
          do: List.delete_at(conditions, index),
          else: List.replace_at(conditions, index, change.(condition))

      settings =
        if conditions == [],
          do: Map.delete(settings, list),
          else: Map.put(settings, list, conditions)

      changed(socket, settings(socket.assigns.settings), settings)
    else
      _other ->
        Logger.warning("ResponseCache.Editor ignored a change of condition #{inspect(key)}")
        {:noreply, socket}
    end
  end

  defp conditions(settings, list) do
    settings
    |> Map.get(list)
    |> List.wrap()
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn condition -> Map.new(condition, fn {k, v} -> {to_string(k), v} end) end)
  end

  defp keyed(settings, list) do
    settings
    |> conditions(list)
    |> Enum.with_index()
    |> Map.new(fn {condition, index} -> {"#{list}-#{index}", condition} end)
  end

  # The types a list offers, by the side it is read on. Proxy User reads
  # who sent the request, which only the pipeline editor's own lists offer
  # (its options need the viewer); a stored one still shows.
  defp types("skip_lookup_when"), do: side_types("request")
  defp types("store_when"), do: side_types("response")

  defp side_types(side),
    do: Enum.reject(Conditions.types(side), &(elem(&1, 1) == "proxy_user"))

  # Statuses as a list, each a number when it is one (else as typed, for
  # the save to refuse by name); blank, the default.
  defp put_statuses(response, value) do
    case String.split(value, ~r/[\s,]+/, trim: true) do
      [] ->
        Map.delete(response, "statuses")

      statuses ->
        Map.put(
          response,
          "statuses",
          Enum.map(statuses, fn status ->
            case Integer.parse(status) do
              {number, ""} -> number
              _other -> status
            end
          end)
        )
    end
  end

  defp put_map(settings, key, map) when map == %{}, do: Map.delete(settings, key)
  defp put_map(settings, key, map), do: Map.put(settings, key, map)

  defp map(%{} = map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
  defp map(_none), do: %{}

  defp settings(settings) when is_map(settings),
    do: Map.new(settings, fn {key, value} -> {to_string(key), value} end)

  defp settings(_settings), do: %{}

  defp text(nil), do: ""
  defp text(value) when is_list(value), do: Enum.map_join(value, ", ", &to_string/1)
  defp text(value), do: to_string(value)

  defp on_miss(%{"on_miss" => "fail"}), do: "fail"
  defp on_miss(_settings), do: "run"

  # A stored value the save refuses (`ResponseCache.init/1`), said here.
  defp on_miss_errors(%{"on_miss" => value}) do
    if value in ResponseCache.on_miss_values(),
      do: [],
      else: ["on_miss is \"run\" or \"fail\""]
  end

  defp on_miss_errors(_settings), do: []

  @impl true
  def render(assigns) do
    settings = settings(assigns.settings)
    response = settings |> Map.get("response") |> map()

    assigns =
      assign(assigns,
        values: settings,
        limits: settings |> Map.get("limits") |> map(),
        response: response,
        limit_fields: @limit_fields,
        rules: @rules,
        skip_lookup: keyed(settings, "skip_lookup_when"),
        store_when: keyed(settings, "store_when"),
        request_types: types("skip_lookup_when"),
        response_types: types("store_when"),
        on_miss: on_miss(settings),
        key_suggestions: TemplateSuggestions.for_cache_key(assigns),
        problems: Enum.uniq(on_miss_errors(settings) ++ List.wrap(assigns.errors))
      )

    ~H"""
    <div id={@id} data-step-editor="response_cache" class="group/code">
      <.section_toggle id={@id} editing={@editing_in}>
        Configuration
      </.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p id={"#{@prefix}-cache-help"} class="text-xs text-gray-500 dark:text-gray-300">
          Looks the request up here. A hit answers at once with the stored response and skips to After below its Close; a miss runs on, and its Close in After keeps the response as it reached it.
        </p>
        <div id={"#{@prefix}-cache-settings"} class="grid grid-cols-1 md:grid-cols-4 gap-3">
          <.field
            prefix={@prefix}
            field="key"
            label="Key"
            value={text(@values["key"])}
            placeholder={TemplateSuggestions.cache_key_placeholder()}
            hint={TemplateSuggestions.cache_key_hint()}
            read_only={@read_only}
            myself={@myself}
            mode="template"
            suggestions={@key_suggestions}
            wide
            mono
          />
          <.field
            prefix={@prefix}
            field="store"
            label="Store"
            value={text(@values["store"])}
            placeholder="its own entries"
            read_only={@read_only}
            myself={@myself}
            suggestions={@store_names}
            mono
          />
          <.field
            prefix={@prefix}
            field="ttl"
            label="TTL (seconds)"
            type="number"
            min="0"
            value={text(@values["ttl"])}
            placeholder="store default"
            read_only={@read_only}
            myself={@myself}
          />
          <.field
            prefix={@prefix}
            field="wait_ms"
            label="Wait (ms)"
            type="number"
            min="0"
            max="60000"
            value={text(@values["wait_ms"])}
            placeholder="default"
            read_only={@read_only}
            myself={@myself}
          />
          <.field
            :for={{field, label} <- @limit_fields}
            prefix={@prefix}
            field={field}
            label={label}
            type="number"
            min="1"
            value={text(@limits[field])}
            placeholder="store default"
            read_only={@read_only}
            myself={@myself}
          />
        </div>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Key is a template; blank, the request's method, scheme, host, port, path and query. A TTL of 0 never expires. Store names a tenant store to share entries in; blank, the step keeps entries of its own. Wait is how long a request waits for the same key's run already under way (up to 60000).
        </p>
        <.conditions
          prefix={@prefix}
          list="skip_lookup_when"
          dom="skip-lookup"
          label="Skip the lookup when"
          note="When these all hold, the exchange runs on without a lookup (bypass) and its Close refreshes the entry."
          conditions={@skip_lookup}
          types={@request_types}
          steps_before={@steps_before}
          read_only={@read_only}
          myself={@myself}
        />
        <.conditions
          prefix={@prefix}
          list="store_when"
          dom="store-when"
          label="Keep only when"
          note="Read at the Close, on the response as it reached it: kept only when these all hold; none, it is always kept."
          conditions={@store_when}
          types={@response_types}
          steps_before={@steps_before}
          read_only={@read_only}
          myself={@myself}
        />
        <div id={"#{@prefix}-cache-response"} class="space-y-2">
          <span class="text-xs font-semibold text-gray-700 dark:text-gray-200">Response rules</span>
          <div class="grid grid-cols-1 md:grid-cols-4 gap-3">
            <.field
              prefix={@prefix}
              field="statuses"
              label="Statuses"
              value={text(@response["statuses"])}
              mode="list"
              suggestions={StatusSuggestions.codes()}
              placeholder={Enum.join(ResponseCache.default_statuses(), ", ")}
              read_only={@read_only}
              myself={@myself}
              wide
              mono
            />
          </div>
          <div class="flex flex-wrap items-center gap-4">
            <label
              :for={{rule, label} <- @rules}
              class="inline-flex items-center gap-1 text-xs text-gray-700 dark:text-gray-300"
            >
              <input type="hidden" name={"#{@prefix}-cache-#{rule}"} value="false" />
              <input
                type="checkbox"
                id={"#{@prefix}-cache-#{rule}"}
                name={"#{@prefix}-cache-#{rule}"}
                value="true"
                checked={@response[rule] == true}
                phx-change="change"
                phx-target={@myself}
                disabled={@read_only}
                class="alternera-check"
              /> {label}
            </label>
          </div>
          <p id={"#{@prefix}-cache-response-help"} class="text-xs text-gray-500 dark:text-gray-300">
            Statuses are the ones kept (blank, the default); a body over the value limit is not kept. A hit carries <code class="font-mono">Age</code>.
          </p>
        </div>
        <div id={"#{@prefix}-cache-on_miss"}>
          <span
            id={"#{@prefix}-cache-on_miss-label"}
            class="block text-xs font-medium text-gray-600 dark:text-gray-300"
          >
            On miss
          </span>
          <div
            class="alternera-segmented mt-1"
            role="radiogroup"
            aria-labelledby={"#{@prefix}-cache-on_miss-label"}
          >
            <button
              :for={{value, label} <- [{"run", "Run on"}, {"fail", "Fail (cache_miss, 504)"}]}
              type="button"
              id={"#{@prefix}-cache-on_miss-#{value}"}
              role="radio"
              aria-checked={to_string(@on_miss == value)}
              phx-click="on_miss"
              phx-value-choice={value}
              phx-target={@myself}
              disabled={@read_only}
              class="alternera-segment px-3"
            >
              {label}
            </button>
          </div>
          <p
            id={"#{@prefix}-cache-on_miss-help"}
            class="mt-1 text-xs text-gray-500 dark:text-gray-300"
          >
            {on_miss_help(@on_miss)}
          </p>
        </div>
        <ul
          :if={@problems != []}
          id={"#{@prefix}-cache-problems"}
          class="list-disc pl-5 text-xs text-red-600 dark:text-red-400"
        >
          <li :for={problem <- @problems}>{problem}</li>
        </ul>
      </div>
    </div>
    """
  end

  defp on_miss_help("fail"),
    do:
      "Raises cache_miss when nothing is stored for the key: a Try or On error can answer, else the client gets 504. " <>
        "It does not wait for a fill already under way."

  defp on_miss_help(_run),
    do:
      "Runs the Implementation and the After steps above the Close; the Close keeps what reached it for the next request."

  # One setting: a plain input under its label (`<prefix>-cache-<field>`),
  # sent on its own as `change`, as the cache container's card draws it.
  attr :prefix, :string, required: true
  attr :field, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, default: ""
  attr :type, :string, default: "text"
  attr :wide, :boolean, default: false
  attr :mono, :boolean, default: false
  attr :read_only, :boolean, default: false
  attr :myself, :any, required: true

  attr :suggestions, :any,
    default: nil,
    doc: "what a text field suggests (`SuggestInput`), nil for none"

  attr :mode, :string, default: "value", doc: "the `SuggestInput` mode"
  attr :hint, :string, default: nil, doc: "a line under the field"
  attr :rest, :global, include: ~w(min max placeholder)

  defp field(assigns) do
    ~H"""
    <div class={[@wide && "md:col-span-2"]}>
      <label
        for={"#{@prefix}-cache-#{@field}"}
        class="block text-xs font-medium text-gray-600 dark:text-gray-300"
      >
        {@label}
      </label>
      <.suggest_input
        :if={@suggestions}
        id={"#{@prefix}-cache-#{@field}"}
        name={"#{@prefix}-cache-#{@field}"}
        value={@value}
        mode={@mode}
        suggestions={@suggestions}
        spellcheck="false"
        phx-change="change"
        phx-target={@myself}
        phx-debounce="300"
        disabled={@read_only}
        class={["alternera-input-sm w-full", @mono && "font-mono"]}
        wrapper_class="mt-1"
        {@rest}
      />
      <input
        :if={!@suggestions}
        type={@type}
        id={"#{@prefix}-cache-#{@field}"}
        name={"#{@prefix}-cache-#{@field}"}
        value={@value}
        autocomplete="off"
        spellcheck="false"
        phx-change="change"
        phx-target={@myself}
        phx-debounce="300"
        disabled={@read_only}
        class={["alternera-input-sm mt-1 w-full", @mono && "font-mono"]}
        {@rest}
      />
      <p
        :if={@hint}
        id={"#{@prefix}-cache-#{@field}-hint"}
        class="mt-1 text-xs text-gray-500 dark:text-gray-300 break-words"
      >
        {@hint}
      </p>
    </div>
    """
  end

  # A condition list, as the cache container's card draws its When boxes:
  # the picker (its owner is the list) and the condition editor's rows.
  attr :prefix, :string, required: true
  attr :list, :string, required: true
  attr :dom, :string, required: true
  attr :label, :string, required: true
  attr :note, :string, required: true
  attr :conditions, :map, required: true
  attr :types, :list, required: true
  attr :steps_before, :list, default: []
  attr :read_only, :boolean, default: false
  attr :myself, :any, required: true

  defp conditions(assigns) do
    ~H"""
    <div
      id={"#{@prefix}-cache-#{@dom}"}
      class="space-y-1 rounded-md border border-gray-200 bg-gray-50 p-2 dark:border-gray-700 dark:bg-gray-900/40"
    >
      <div class="flex flex-wrap items-center gap-2">
        <span class="text-xs font-semibold uppercase tracking-wide text-gray-700 dark:text-gray-200">
          {@label}
        </span>
        <Conditions.picker
          :if={not @read_only}
          id={"#{@prefix}-cache-#{@dom}-add-condition"}
          owner={@list}
          types={@types}
          target={@myself}
          aria_label={"Add a #{@label} condition"}
        />
      </div>
      <p class="text-xs text-gray-500 dark:text-gray-300">{@note}</p>
      <p :if={@conditions == %{}} class="text-xs text-gray-500 dark:text-gray-300">
        No conditions.
      </p>
      <Conditions.rows
        text_event="keyup"
        id_prefix={"#{@prefix}-cache-condition-"}
        conditions={@conditions}
        target={@myself}
        steps_before={@steps_before}
        numbered_labels
      />
    </div>
    """
  end
end
