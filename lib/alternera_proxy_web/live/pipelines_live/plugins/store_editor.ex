defmodule AlterneraProxyWeb.PipelinesLive.Plugins.StoreEditor do
  @moduledoc """
  Editor for a Store step's settings (`AlterneraProxy.Plugins.Store`),
  mounted by the pipeline editor once per step:

    * **Operation** (`operation`): get, put, update or delete. A switch
      keeps the store, the key and the To rows and drops the settings the
      new operation does not take (the plugin refuses unknown ones).
    * **Store** (`store`), with the tenant's known store names as
      suggestions, and **Key** (`key`, a template).
    * get: **Default** (`default`, a template; blank: none, so a missing
      key fails with `store_key_not_found`).
    * put: **Source**, a **Value** (`value`) or **From** (`from`, a
      location picked with the `LocationPicker`); a value is **Text** (a
      template) or **JSON** (written as it is). JSON that does not parse
      shows the problem under the field and the step keeps its last valid
      value. **TTL** (`ttl`, seconds; blank: the store's default) and
      **Only if absent** (`if_absent`).
    * update: **Mode** (`mode`): replace and merge take a value or from
      as put does, increment takes **By** (`by`, a number); increment and
      merge take **Create if missing** (`create_if_missing`; a select of
      From Configuration / On / Off while a Configuration step may set it,
      `ByMatch`) with an **Initial** value (`initial`, JSON when it parses, else text), and
      every mode a TTL.
    * delete: nothing more.
    * invalidate: no store and no key; **Cache** (`cache`, the id of a
      cache container of this pipeline, a select of `cache_ids` when the
      pipeline editor hands them, else text) and **Inputs** (`inputs`, a
      JSON object of key placeholder to template, e.g.
      `{"path": "/rates/${var.cur}"}`). Inputs that do not parse, or are
      not an object of text, show the problem under the field and the step
      keeps its last valid inputs.
    * **To** (`targets`), the `TargetList` of `Plugins.Store.outputs/0`.

  Booleans are stored only when true, blank fields are left out. Assigns
  from the pipeline editor: `id`, `prefix`, `node_key`, `settings` (with
  the step's side in `direction`), `errors`, `read_only`, `json_paths`,
  `name_hints`, `steps_before`, `cache_ids` (nil when unknown),
  `tenant_id` and `notify`. Fields report
  through `change` (`_target` naming the field), From through
  `location`, the To list through `targets`, `add_target` and
  `remove_target`; the settings go to the pipeline editor with
  `PipelinesLive.Editor.notify_step_settings_changed/2`.
  """
  use AlterneraProxyWeb, :live_component
  require Logger

  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Pipelines.StoreRefs
  alias AlterneraProxy.Plugin.Editor.ByMatch
  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxy.Plugin.Editor.TargetList
  alias AlterneraProxy.Plugin.Editor.TemplateSuggestions
  alias AlterneraProxy.Plugins.Store, as: StorePlugin
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepFields

  @operations [
    {"Get", "get"},
    {"Put", "put"},
    {"Update", "update"},
    {"Delete", "delete"},
    {"List", "list"},
    {"Invalidate a cache", "invalidate"}
  ]
  @modes [{"Replace", "replace"}, {"Increment", "increment"}, {"Merge", "merge"}]
  @sources [{"Value", "value"}, {"From", "from"}]
  @value_kinds [{"Text (a template)", "text"}, {"JSON", "json"}]

  @common ~w(operation store key direction targets)
  @op_keys %{
    "get" => ~w(default),
    "put" => ~w(value from ttl if_absent),
    "update" => ~w(mode value from by create_if_missing initial ttl),
    "delete" => [],
    "list" => ~w(prefix limit),
    "invalidate" => ~w(cache inputs)
  }
  @all_keys @common ++ Enum.uniq(Enum.flat_map(Map.values(@op_keys), & &1))

  @input_class "alternera-input-sm w-full"
  @select_class "alternera-input-sm"
  @checkbox_class "alternera-check"

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_new(:errors, fn -> [] end)
      |> assign_new(:configured, fn -> %{} end)
      |> assign_new(:read_only, fn -> false end)
      |> assign_new(:editing_in, fn -> nil end)
      |> assign_new(:json_paths, fn -> %{} end)
      |> assign_new(:name_hints, fn -> %{} end)
      |> assign_new(:steps_before, fn -> [] end)
      |> assign_new(:tenant_id, fn -> nil end)
      |> assign_new(:value_as, fn -> nil end)
      |> assign_new(:value_draft, fn -> nil end)
      |> assign_new(:value_error, fn -> nil end)
      |> assign_new(:inputs_draft, fn -> nil end)
      |> assign_new(:inputs_error, fn -> nil end)
      |> assign_new(:cache_ids, fn -> nil end)
      |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])

    # `store_names` is a prop; an editor mounted without it reads them.
    {:ok,
     assign_new(socket, :store_names, fn -> StoreRefs.tenant_names(socket.assigns.tenant_id) end)}
  end

  # The step editors style their own controls (`@input_class`): the
  # application's `<.input>` keeps its own classes and drops a `class`
  # passed to it, which leaves a text field with no border. So the fields
  # here are plain elements under a label, as in the sibling editors
  # (`ReturnEditor`).
  attr :type, :string, default: "text"
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :options, :list, default: []
  attr :checked, :boolean, default: false
  attr :class, :any, default: nil

  attr :suggestions, :any,
    default: nil,
    doc: "the `${…}` references a template field suggests (JSON); nil for a plain field"

  attr :rest, :global,
    include: ~w(placeholder autocomplete spellcheck min rows disabled phx-debounce)

  defp store_field(%{type: "select"} = assigns) do
    ~H"""
    <div>
      <label for={@id} class={label_class()}>{@label}</label>
      <select id={@id} name={@name} class={["block w-full", @class]} {@rest}>
        {Phoenix.HTML.Form.options_for_select(@options, @value)}
      </select>
    </div>
    """
  end

  # A template field: the same label over a `SuggestInput` in template
  # mode, a textarea one for a textarea.
  defp store_field(%{suggestions: suggestions} = assigns) when not is_nil(suggestions) do
    ~H"""
    <div>
      <label for={@id} class={label_class()}>{@label}</label>
      <.suggest_input
        type={@type}
        id={@id}
        name={@name}
        value={@value}
        mode="template"
        suggestions={@suggestions}
        class={@class}
        {Map.delete(@rest, :autocomplete)}
      />
    </div>
    """
  end

  defp store_field(%{type: "textarea"} = assigns) do
    ~H"""
    <div>
      <label for={@id} class={label_class()}>{@label}</label>
      <textarea id={@id} name={@name} class={@class} {@rest}>{Phoenix.HTML.Form.normalize_value("textarea", @value)}</textarea>
    </div>
    """
  end

  defp store_field(%{type: "checkbox"} = assigns) do
    ~H"""
    <label for={@id} class="inline-flex items-center gap-2 text-sm text-gray-700 dark:text-gray-300">
      <input type="hidden" name={@name} value="false" disabled={@rest[:disabled]} />
      <input
        type="checkbox"
        id={@id}
        name={@name}
        value="true"
        checked={@checked}
        class={@class}
        {@rest}
      />
      {@label}
    </label>
    """
  end

  defp store_field(assigns) do
    ~H"""
    <div>
      <label for={@id} class={label_class()}>{@label}</label>
      <input type={@type} id={@id} name={@name} value={@value} class={@class} {@rest} />
    </div>
    """
  end

  defp label_class, do: "block text-xs font-medium text-gray-700 dark:text-gray-300"

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "StoreEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    settings = settings(socket.assigns.settings)
    field = String.replace_prefix(name, socket.assigns.prefix <> "-", "")
    change(socket, settings, field, Map.fetch!(params, name))
  end

  def handle_event("change", params, socket) do
    Logger.warning("StoreEditor ignored a change of #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # From: the kind select or the name/path field.
  def handle_event("location", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)
    side = side(settings)

    case LocationPicker.changed(params, prefix, %{"source" => settings["from"]}, side) do
      {:ok, changed} ->
        from = Map.get(changed, "source", %{"in" => LocationPicker.default_body("source", side)})
        put_settings(socket, settings |> Map.delete("value") |> Map.put("from", from))

      :error ->
        Logger.warning("StoreEditor ignored a location change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  def handle_event("targets", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)

    case TargetList.changed(params, prefix, rows(settings), side(settings), StorePlugin.outputs()) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning("StoreEditor ignored a To row change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  def handle_event("add_target", _params, socket) do
    settings = settings(socket.assigns.settings)

    put_settings(
      socket,
      put_rows(settings, TargetList.add(rows(settings), StorePlugin.outputs()))
    )
  end

  def handle_event("remove_target", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)

    case TargetList.remove(rows(settings), row) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning("StoreEditor ignored remove_target #{inspect(row)}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("StoreEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # -- field changes ----------------------------------------------------------

  defp change(socket, settings, "operation", op) when is_map_key(@op_keys, op) do
    kept = Map.take(settings, @common ++ Map.fetch!(@op_keys, op))
    # A list reads the whole store: it takes no key. An invalidate names a
    # cache, whose store and key template it uses: neither.
    kept =
      case op do
        "list" -> Map.delete(kept, "key")
        "invalidate" -> Map.drop(kept, ["store", "key"])
        _other -> kept
      end

    settings =
      case op do
        "put" -> ensure_source(kept)
        "update" -> kept |> Map.put_new("mode", "replace") |> fit_mode()
        _other -> kept
      end

    socket
    |> reset_value_draft()
    |> assign(inputs_draft: nil, inputs_error: nil)
    |> put_settings(Map.put(settings, "operation", op))
  end

  defp change(socket, settings, "store", text) when is_binary(text),
    do: put_settings(socket, Map.put(settings, "store", String.trim(text)))

  defp change(socket, settings, "key", text) when is_binary(text),
    do: put_settings(socket, Map.put(settings, "key", text))

  defp change(socket, settings, "default", text) when is_binary(text),
    do: put_settings(socket, put_present(settings, "default", text))

  defp change(socket, settings, "mode", mode) when mode in ~w(replace increment merge) do
    socket |> reset_value_draft() |> put_settings(fit_mode(Map.put(settings, "mode", mode)))
  end

  defp change(socket, settings, "source", "value") do
    socket
    |> reset_value_draft()
    |> put_settings(settings |> Map.delete("from") |> Map.put_new("value", empty_value(settings)))
  end

  defp change(socket, settings, "source", "from") do
    from = %{"in" => LocationPicker.default_body("source", side(settings))}

    socket
    |> reset_value_draft()
    |> put_settings(settings |> Map.delete("value") |> Map.put_new("from", from))
  end

  # Text → JSON parses what is there; JSON → text keeps it as typed.
  defp change(socket, settings, "value-as", "json") do
    socket = assign(socket, :value_as, "json")

    case settings["value"] do
      text when is_binary(text) -> set_json_value(socket, settings, text)
      _json -> {:noreply, socket}
    end
  end

  defp change(socket, settings, "value-as", "text") do
    text = socket.assigns.value_draft || value_text(settings["value"])

    socket
    |> assign(:value_as, "text")
    |> reset_value_draft()
    |> put_settings(settings |> Map.delete("from") |> Map.put("value", text))
  end

  defp change(socket, settings, "value", text) when is_binary(text) do
    if value_as(socket.assigns.value_as, settings) == "json" do
      set_json_value(socket, settings, text)
    else
      put_settings(socket, settings |> Map.delete("from") |> Map.put("value", text))
    end
  end

  defp change(socket, settings, "cache", text) when is_binary(text),
    do: put_settings(socket, put_present(settings, "cache", String.trim(text)))

  defp change(socket, settings, "inputs", text) when is_binary(text) do
    case inputs(text) do
      {:ok, inputs} ->
        socket
        |> assign(inputs_draft: nil, inputs_error: nil)
        |> put_settings(put_inputs(settings, inputs))

      {:error, message} ->
        {:noreply, assign(socket, inputs_draft: text, inputs_error: message)}
    end
  end

  defp change(socket, settings, "prefix", text) when is_binary(text),
    do: put_settings(socket, put_present(settings, "prefix", text))

  defp change(socket, settings, "limit", text) when is_binary(text),
    do: put_settings(socket, put_parsed(settings, "limit", text, &parse_integer/1))

  defp change(socket, settings, "ttl", text) when is_binary(text),
    do: put_settings(socket, put_parsed(settings, "ttl", text, &parse_integer/1))

  defp change(socket, settings, "by", text) when is_binary(text),
    do: put_settings(socket, put_parsed(settings, "by", text, &parse_number/1))

  defp change(socket, settings, "initial", text) when is_binary(text),
    do: put_settings(socket, put_parsed(settings, "initial", text, &parse_initial/1))

  defp change(socket, settings, "if-absent", checked),
    do: put_settings(socket, put_flag(settings, "if_absent", checked == "true"))

  defp change(socket, settings, "create-if-missing", "true"),
    do: put_settings(socket, Map.put(settings, "create_if_missing", true))

  # The select's Off, while a Configuration step may set it: stored, so the
  # step's own choice wins. The checkbox's unchecked "false" drops the key.
  defp change(socket, settings, "create-if-missing", "false") do
    if ByMatch.configurable?(StorePlugin, "create_if_missing"),
      do:
        put_settings(
          socket,
          settings |> Map.put("create_if_missing", false) |> Map.delete("initial")
        ),
      else: put_settings(socket, Map.drop(settings, ["create_if_missing", "initial"]))
  end

  # The select's From Configuration: left out; Initial stays for it.
  defp change(socket, settings, "create-if-missing", ""),
    do: put_settings(socket, Map.delete(settings, "create_if_missing"))

  defp change(socket, settings, "create-if-missing", _unchecked),
    do: put_settings(socket, Map.drop(settings, ["create_if_missing", "initial"]))

  defp change(socket, _settings, field, value) do
    Logger.warning("StoreEditor ignored a change of #{field} to #{inspect(value)}")
    {:noreply, socket}
  end

  defp set_json_value(socket, settings, text) do
    case Jason.decode(text) do
      {:ok, value} ->
        socket
        |> assign(:value_draft, nil)
        |> assign(:value_error, nil)
        |> put_settings(settings |> Map.delete("from") |> Map.put("value", value))

      {:error, %Jason.DecodeError{} = error} ->
        {:noreply,
         socket
         |> assign(:value_draft, text)
         |> assign(:value_error, "not JSON: " <> Exception.message(error))}
    end
  end

  # An invalidate's inputs: blank is none; else a JSON object of
  # placeholder to text.
  defp inputs(text) do
    case String.trim(text) do
      "" ->
        {:ok, %{}}

      trimmed ->
        case Jason.decode(trimmed) do
          {:ok, %{} = inputs} ->
            if Enum.all?(inputs, fn {_name, value} -> is_binary(value) end),
              do: {:ok, inputs},
              else: {:error, "each input must be text (a template)"}

          {:ok, _other} ->
            {:error, ~s(not an object: write {"path": "/rates/${var.cur}"})}

          {:error, %Jason.DecodeError{} = error} ->
            {:error, "not JSON: " <> Exception.message(error)}
        end
    end
  end

  defp put_inputs(settings, inputs) when map_size(inputs) == 0, do: Map.delete(settings, "inputs")
  defp put_inputs(settings, inputs), do: Map.put(settings, "inputs", inputs)

  defp inputs_text(%{} = inputs) when map_size(inputs) > 0,
    do: Jason.encode!(inputs, pretty: true)

  defp inputs_text(_none), do: ""

  # The caches a Cache select offers: the pipeline's, and the one the step
  # names when the pipeline has it no more.
  defp cache_options(ids, current) do
    ids = if current in [nil, ""] or current in ids, do: ids, else: ids ++ [current]
    [{"Pick a cache", ""} | Enum.map(ids, &{&1, &1})]
  end

  defp reset_value_draft(socket) do
    socket
    |> assign(:value_as, nil)
    |> assign(:value_draft, nil)
    |> assign(:value_error, nil)
  end

  # The settings a mode takes: increment a number `by`, replace and merge
  # a value or from; create_if_missing and initial only for increment and
  # merge.
  defp fit_mode(%{"mode" => "increment"} = settings),
    do: Map.drop(settings, ["value", "from"])

  defp fit_mode(%{"mode" => "replace"} = settings),
    do: settings |> Map.drop(["by", "create_if_missing", "initial"]) |> ensure_source()

  defp fit_mode(%{"mode" => "merge"} = settings),
    do: settings |> Map.delete("by") |> ensure_source()

  defp fit_mode(settings), do: settings

  defp ensure_source(%{"from" => _from} = settings), do: settings
  defp ensure_source(settings), do: Map.put_new(settings, "value", empty_value(settings))

  defp empty_value(%{"operation" => "update", "mode" => "merge"}), do: %{}
  defp empty_value(_settings), do: ""

  defp put_present(settings, key, ""), do: Map.delete(settings, key)
  defp put_present(settings, key, text), do: Map.put(settings, key, text)

  # A field that does not parse is kept as typed, so the save names it.
  defp put_parsed(settings, key, text, parse) do
    case String.trim(text) do
      "" -> Map.delete(settings, key)
      trimmed -> Map.put(settings, key, parse.(trimmed))
    end
  end

  defp put_flag(settings, key, true), do: Map.put(settings, key, true)
  defp put_flag(settings, key, false), do: Map.delete(settings, key)

  defp parse_integer(text) do
    case Integer.parse(text) do
      {int, ""} -> int
      _other -> text
    end
  end

  defp parse_number(text) do
    case Integer.parse(text) do
      {int, ""} ->
        int

      _other ->
        case Float.parse(text) do
          {float, ""} -> float
          _not_a_number -> text
        end
    end
  end

  defp parse_initial(text) do
    case Jason.decode(text) do
      {:ok, value} -> value
      {:error, _not_json} -> text
    end
  end

  # The pipeline editor hears of a change only when the settings changed.
  defp put_settings(socket, settings) do
    if settings == settings(socket.assigns.settings) do
      {:noreply, socket}
    else
      Editor.notify_step_settings_changed(socket.assigns, settings)
      {:noreply, assign(socket, :settings, settings)}
    end
  end

  # Only the keys the plugin reads, string keys; `targets` only with rows.
  defp settings(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    settings
    |> Map.take(@all_keys)
    |> put_rows(TargetList.rows(settings, StorePlugin.outputs()))
  end

  defp settings(_settings), do: %{}

  defp rows(settings), do: TargetList.rows(settings, StorePlugin.outputs())

  defp put_rows(settings, []), do: Map.delete(settings, "targets")
  defp put_rows(settings, rows), do: Map.put(settings, "targets", rows)

  defp side(%{"direction" => "response"}), do: "response"
  defp side(%{"direction" => "answer"}), do: "answer"
  defp side(_settings), do: "request"

  defp operation(%{"operation" => op}) when is_map_key(@op_keys, op), do: op
  defp operation(_settings), do: "get"

  defp mode(%{"mode" => mode}) when mode in ~w(replace increment merge), do: mode
  defp mode(_settings), do: "replace"

  defp source(%{"from" => _from}), do: "from"
  defp source(_settings), do: "value"

  defp value_as(nil, %{"value" => value}) when not is_binary(value) and not is_nil(value),
    do: "json"

  defp value_as(nil, _settings), do: "text"
  defp value_as(chosen, _settings), do: chosen

  defp value_text(nil), do: ""
  defp value_text(text) when is_binary(text), do: text
  defp value_text(value), do: Jason.encode!(value, pretty: true)

  defp field_text(nil), do: ""
  defp field_text(text) when is_binary(text), do: text
  defp field_text(value), do: Jason.encode!(value)

  # -- render -----------------------------------------------------------------

  # The select's value while a Configuration step may set it: "" leaves it
  # to that step.
  defp create_if_missing_value(true), do: "true"
  defp create_if_missing_value(false), do: "false"
  defp create_if_missing_value(_absent), do: ""

  @impl true
  def render(assigns) do
    # The From Configuration fields' context (`ByMatch.context/3`).
    assigns =
      assign(
        assigns,
        :by_match,
        ByMatch.context(StorePlugin, assigns[:configured], assigns[:settings])
      )

    settings = settings(assigns.settings)
    operation = operation(settings)
    mode = mode(settings)
    value_as = value_as(assigns.value_as, settings)

    assigns =
      assign(assigns,
        operation: operation,
        operations: @operations,
        mode: mode,
        modes: @modes,
        source: source(settings),
        sources: @sources,
        value_as_now: value_as,
        value_kinds: @value_kinds,
        store: field_text(settings["store"]),
        key: field_text(settings["key"]),
        list_prefix: field_text(settings["prefix"]),
        limit: field_text(settings["limit"]),
        default: field_text(settings["default"]),
        value: assigns.value_draft || value_text(settings["value"]),
        ttl: field_text(settings["ttl"]),
        by: field_text(settings["by"]),
        initial: field_text(settings["initial"]),
        if_absent: settings["if_absent"] == true,
        create_if_missing: settings["create_if_missing"] == true,
        create_by_match: ByMatch.configurable?(StorePlugin, "create_if_missing"),
        create_if_missing_value: create_if_missing_value(settings["create_if_missing"]),
        cache: field_text(settings["cache"]),
        cache_select?: is_list(assigns.cache_ids) and assigns.cache_ids != [],
        cache_options: cache_options(assigns.cache_ids || [], settings["cache"]),
        inputs_text: assigns.inputs_draft || inputs_text(settings["inputs"]),
        takes_value?: operation == "put" or (operation == "update" and mode in ~w(replace merge)),
        picker_settings: %{"source" => settings["from"]},
        rows: rows(settings),
        side: side(settings),
        outputs: StorePlugin.outputs(),
        location_hints:
          LocationPicker.hints(assigns.name_hints || %{}, assigns.json_paths || %{}),
        template_suggestions: TemplateSuggestions.for_step(assigns),
        input_class: @input_class,
        select_class: @select_class,
        checkbox_class: @checkbox_class
      )

    ~H"""
    <div id={@id} data-step-editor="store" class="group/code">
      <StepFields.section_toggle id={@id} editing={@editing_in}>
        Configuration
      </StepFields.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Reads or writes one key of a tenant store. Stores are kept in memory on each proxy instance, shared by the tenant's pipelines and scripts, and empty after a restart.
        </p>

        <p :if={@operation == "invalidate"} class="text-xs text-gray-500 dark:text-gray-300">
          Removes the entry a cache container of this pipeline would use: its key template is resolved on this exchange, with the inputs in place of what the exchange has. It takes no store and no key. Outputs deleted and key.
        </p>

        <div class="grid grid-cols-1 md:grid-cols-3 gap-3">
          <.store_field
            type="select"
            id={"#{@prefix}-operation"}
            name={"#{@prefix}-operation"}
            label="Operation"
            options={@operations}
            value={@operation}
            phx-change="change"
            phx-target={@myself}
            disabled={@read_only}
            class={@select_class}
          />
          <div :if={@operation != "invalidate"}>
            <label for={"#{@prefix}-store"} class={label_class()}>Store</label>
            <.suggest_input
              id={"#{@prefix}-store"}
              name={"#{@prefix}-store"}
              value={@store}
              suggestions={@store_names}
              placeholder="tokens"
              spellcheck="false"
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              disabled={@read_only}
              class={@input_class <> " font-mono"}
            />
          </div>
          <.store_field
            :if={@operation not in ~w(list invalidate)}
            type="text"
            id={"#{@prefix}-key"}
            suggestions={@template_suggestions}
            name={"#{@prefix}-key"}
            label="Key"
            value={@key}
            {ByMatch.field(@by_match, "key", example: "${path}")}
            autocomplete="off"
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            disabled={@read_only}
            class={@input_class <> " font-mono"}
          />
        </div>

        <div :if={@operation == "list"} class="grid grid-cols-1 md:grid-cols-3 gap-3">
          <div class="md:col-span-2">
            <.store_field
              type="text"
              id={"#{@prefix}-prefix"}
              suggestions={@template_suggestions}
              name={"#{@prefix}-prefix"}
              label="Key prefix"
              value={@list_prefix}
              {ByMatch.field(@by_match, "prefix", default: "every key")}
              autocomplete="off"
              spellcheck="false"
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              disabled={@read_only}
              class={@input_class <> " font-mono"}
            />
          </div>
          <.store_field
            type="number"
            id={"#{@prefix}-limit"}
            name={"#{@prefix}-limit"}
            label="Limit"
            value={@limit}
            min="1"
            {ByMatch.field(@by_match, "limit", default: "100")}
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            disabled={@read_only}
            class={@input_class}
          />
          <p class="md:col-span-3 text-xs text-gray-500 dark:text-gray-300">
            The entries whose key starts with the prefix (a template), roughly oldest written first, as a list of key, value and age; at most the limit (1 to 1000). Truncated says more matched.
          </p>
        </div>

        <div :if={@operation == "invalidate"} class="space-y-2">
          <.store_field
            :if={@cache_select?}
            type="select"
            id={"#{@prefix}-cache"}
            name={"#{@prefix}-cache"}
            label="Cache"
            options={@cache_options}
            value={@cache}
            phx-change="change"
            phx-target={@myself}
            disabled={@read_only}
            class={@select_class}
          />
          <.store_field
            :if={not @cache_select?}
            type="text"
            id={"#{@prefix}-cache"}
            name={"#{@prefix}-cache"}
            label="Cache"
            value={@cache}
            placeholder="the id of a cache container in this pipeline"
            autocomplete="off"
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            disabled={@read_only}
            class={@input_class <> " font-mono"}
          />
          <.store_field
            type="textarea"
            id={"#{@prefix}-inputs"}
            suggestions={@template_suggestions}
            name={"#{@prefix}-inputs"}
            label="Inputs"
            value={@inputs_text}
            rows="3"
            placeholder={~s({"path": "/rates/${var.cur}"})}
            spellcheck="false"
            phx-change="change"
            phx-debounce="400"
            phx-target={@myself}
            disabled={@read_only}
            class={@input_class <> " font-mono"}
          />
          <p
            :if={@inputs_error}
            id={"#{@prefix}-inputs-error"}
            class="text-xs text-red-600 dark:text-red-400"
          >
            {@inputs_error}; the step keeps its last valid inputs.
          </p>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            A JSON object of key placeholder (method, path, query, header.&lt;name&gt;, var.&lt;name&gt; …) to a template, used in place of what the exchange has; blank, the exchange's own.
          </p>
        </div>

        <div :if={@operation == "get"}>
          <.store_field
            type="text"
            id={"#{@prefix}-default"}
            suggestions={@template_suggestions}
            name={"#{@prefix}-default"}
            label="Default"
            value={@default}
            placeholder="none: a missing key fails with store_key_not_found"
            autocomplete="off"
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            disabled={@read_only}
            class={@input_class <> " font-mono"}
          />
          <p class="text-xs text-gray-500 dark:text-gray-300">
            The value when the key is missing, a template; it is not written back.
          </p>
        </div>

        <div :if={@operation == "update"}>
          <.store_field
            type="select"
            id={"#{@prefix}-mode"}
            name={"#{@prefix}-mode"}
            label="Mode"
            options={@modes}
            value={@mode}
            phx-change="change"
            phx-target={@myself}
            disabled={@read_only}
            class={@select_class}
          />
          <p class="text-xs text-gray-500 dark:text-gray-300">
            Replace writes an existing key only; increment adds By to a number; merge adds an object's fields to a stored object. Each is atomic per key.
          </p>
        </div>

        <div :if={@takes_value?} class="space-y-2">
          <div class="flex flex-wrap gap-3">
            <.store_field
              type="select"
              id={"#{@prefix}-source"}
              name={"#{@prefix}-source"}
              label="Source"
              options={@sources}
              value={@source}
              phx-change="change"
              phx-target={@myself}
              disabled={@read_only}
              class={@select_class}
            />
            <.store_field
              :if={@source == "value"}
              type="select"
              id={"#{@prefix}-value-as"}
              name={"#{@prefix}-value-as"}
              label="Value is"
              options={@value_kinds}
              value={@value_as_now}
              phx-change="change"
              phx-target={@myself}
              disabled={@read_only}
              class={@select_class}
            />
          </div>
          <div :if={@source == "value"}>
            <.store_field
              type="textarea"
              id={"#{@prefix}-value"}
              suggestions={if(@value_as_now != "json", do: @template_suggestions)}
              name={"#{@prefix}-value"}
              label="Value"
              value={@value}
              rows="3"
              {ByMatch.field(@by_match, "value", fallback:
                    if(@value_as_now == "json",
                      do: ~s({"seen": true}),
                      else: "a template: ${input.name}, ${steps.id.body}, ${var.name}"
                    ))}
              spellcheck="false"
              phx-change="change"
              phx-debounce="400"
              phx-target={@myself}
              disabled={@read_only}
              class={@input_class <> " font-mono"}
            />
            <p
              :if={@value_error}
              id={"#{@prefix}-value-error"}
              class="text-xs text-red-600 dark:text-red-400"
            >
              {@value_error}; the step keeps its last valid value.
            </p>
          </div>
          <LocationPicker.grid :if={@source == "from"} id={"#{@prefix}-locations"}>
            <LocationPicker.picker
              prefix={@prefix}
              role="source"
              label="From"
              error={LocationPicker.error_for(@errors, "source")}
              side={@side}
              settings={@picker_settings}
              hints={@location_hints}
              target={@myself}
              input_class={@input_class}
              steps_before={@steps_before}
            />
          </LocationPicker.grid>
        </div>

        <div :if={@operation == "update" and @mode == "increment"}>
          <.store_field
            type="text"
            id={"#{@prefix}-by"}
            name={"#{@prefix}-by"}
            label="By"
            value={@by}
            {ByMatch.field(@by_match, "by", default: "1")}
            inputmode="decimal"
            autocomplete="off"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            disabled={@read_only}
            class={@input_class}
          />
        </div>

        <div :if={@operation == "update" and @mode in ~w(increment merge)} class="space-y-2">
          <%!-- A Configuration step may set it (`ByMatch`): a select whose
               first choice leaves it out, in place of the checkbox. --%>
          <.store_field
            :if={@create_by_match}
            type="select"
            id={"#{@prefix}-create-if-missing"}
            name={"#{@prefix}-create-if-missing"}
            label="Create if missing"
            options={[
              {ByMatch.choice_label(@by_match, "create_if_missing", "off"), ""},
              {"On", "true"},
              {"Off", "false"}
            ]}
            value={@create_if_missing_value}
            title={ByMatch.title(@by_match, "create_if_missing", default: "off")}
            phx-change="change"
            phx-target={@myself}
            disabled={@read_only}
            class={@select_class}
          />
          <.store_field
            :if={not @create_by_match}
            type="checkbox"
            id={"#{@prefix}-create-if-missing"}
            name={"#{@prefix}-create-if-missing"}
            label="Create if missing"
            checked={@create_if_missing}
            phx-change="change"
            phx-target={@myself}
            disabled={@read_only}
            class={@checkbox_class}
          />
          <.store_field
            :if={@create_if_missing or (@create_by_match and @create_if_missing_value == "")}
            type="text"
            id={"#{@prefix}-initial"}
            name={"#{@prefix}-initial"}
            label="Initial"
            value={@initial}
            {ByMatch.field(@by_match, "initial", default: if(@mode == "merge", do: "{}", else: "0"))}
            autocomplete="off"
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            disabled={@read_only}
            class={@input_class <> " font-mono"}
          />
        </div>

        <div :if={@operation in ~w(put update)} class="flex flex-wrap items-end gap-4">
          <div class="w-40">
            <.store_field
              type="number"
              id={"#{@prefix}-ttl"}
              name={"#{@prefix}-ttl"}
              label="TTL (seconds)"
              value={@ttl}
              min="0"
              {ByMatch.field(@by_match, "ttl", default: if(@operation == "put", do: "store default", else: "keep current"))}
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              disabled={@read_only}
              class={@input_class}
            />
          </div>
          <.store_field
            :if={@operation == "put"}
            type="checkbox"
            id={"#{@prefix}-if-absent"}
            name={"#{@prefix}-if-absent"}
            label="Only if absent"
            checked={@if_absent}
            phx-change="change"
            phx-target={@myself}
            disabled={@read_only}
            class={@checkbox_class}
          />
        </div>

        <TargetList.list
          prefix={@prefix}
          rows={@rows}
          outputs={@outputs}
          side={@side}
          errors={@errors}
          hints={@location_hints}
          target={@myself}
          input_class={@input_class}
          select_class={@select_class}
        />
      </div>
    </div>
    """
  end
end
