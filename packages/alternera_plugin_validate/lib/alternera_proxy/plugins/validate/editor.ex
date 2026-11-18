defmodule AlterneraProxy.Plugins.Validate.Editor do
  @moduledoc """
  Editor for a Validate JSON step's settings (`AlterneraProxy.Plugins.Validate`),
  mounted by the pipeline editor once per step:

    * **JSON Schema**, a textarea holding the schema as JSON. Text that
      parses as a JSON object is the step's `schema`; any other text is
      kept as typed, shown with the parse problem under the field, and
      refused by name on save.
    * On a response, **Schemas** chooses One schema or By status
      (`schemas`): one row per status, each a status (`200`, `4XX` or
      `default`) and a schema textarea parsed the same way, listed exact
      statuses first, then classes, then default. A status renamed to one
      already listed is not taken and says so; Add status adds a row with
      no status, which save refuses until one is typed. Switching to By
      status puts the one schema under `default`; switching back keeps
      `default`'s schema, or the first row's.
    * **Schema versions**, under the schema: one row per namespace the
      schemas' `registry:<namespace>/<schema>` references name, with the
      version they read (`registry:common/Health@^1.0`), suggested from
      the releases of the API definition of that namespace
      (`api_definitions`, `Plugin.Editor.DefinitionVersion`). A version
      typed there is written into every reference of that namespace, in
      every status's schema; `draft`, or nothing, drops it, so the
      references read the stored schemas. References that name different
      versions show none until one is typed. Only data keywords (`const`,
      `enum`, `default`, `examples`) are left as written; under
      `properties`, `$defs` and the other keywords that map names to
      schemas, such a word is a name and its schema is read.
    * **On mismatch**, Fail or Continue (`on_invalid`): stored only as
      `"continue"`, the key left out for the default, Fail. While a
      Configuration step may set it (`Editor.ByMatch`), a first choice
      "From Configuration (fail the step)" leaves it out and Fail is
      stored, so the step's own choice wins. With Continue
      a mismatch does not fail the step; it writes `valid` and `errors`
      where the To rows say, for later steps to read.
    * **To** (`targets`), the `TargetList` of `Plugins.Validate.outputs/0`
      (`valid`, `errors`): none by default, and left out of the settings
      while there are none.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings` (with the step's side in `direction`), `errors`,
  `read_only`, `json_paths`, `name_hints`, `api_definitions` and `notify`
  (it ignores the others). The schema and On mismatch report as they change (`change`,
  `_target` naming the field), the To list through `targets`,
  `add_target` and `remove_target`. The settings go to the pipeline
  editor with `Plugin.Editor.notify_step_settings_changed/2`.
  """
  use Phoenix.LiveComponent
  require Logger

  import AlterneraProxy.Plugin.Editor
  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Plugin.Editor.ByMatch
  alias AlterneraProxy.Plugin.Editor.DefinitionVersion
  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxy.Plugin.Editor.TargetList
  alias AlterneraProxy.Plugins.Validate

  @input_class "alternera-input-sm w-full font-mono"
  @row_input_class "w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
  @select_class "alternera-input-sm"

  @placeholder ~s({"type": "object", "required": ["id"]})

  @on_invalid [{"Fail the step", "fail"}, {"Continue", "continue"}]

  # Keywords whose values are data, not schemas: a `$ref` there is a value.
  @data_keywords ~w(const enum default examples)
  # Keywords whose values map names to schemas: a name there (`default`
  # under `properties`) is not a keyword.
  @named_keywords ~w(properties patternProperties $defs definitions dependentSchemas dependencies)

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:errors, fn -> [] end)
     |> assign_new(:configured, fn -> %{} end)
     |> assign_new(:read_only, fn -> false end)
     |> assign_new(:parse_error, fn -> nil end)
     |> assign_new(:status_errors, fn -> %{} end)
     |> assign_new(:json_paths, fn -> %{} end)
     |> assign_new(:name_hints, fn -> %{} end)
     |> assign_new(:api_definitions, fn -> [] end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "ValidateEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    case {String.replace_prefix(name, socket.assigns.prefix <> "-", ""), Map.fetch!(params, name)} do
      {"schema", text} when is_binary(text) ->
        {schema, parse_error} = parse(text)
        settings = Map.put(settings(socket.assigns.settings), "schema", schema)
        socket |> assign(:parse_error, parse_error) |> put_settings(settings)

      {"status-" <> rest, value} when is_binary(value) ->
        status_change(socket, rest, value)

      {"namespace-" <> rest, value} when is_binary(value) ->
        namespace_change(socket, rest, value)

      {"on-invalid", "continue"} ->
        put_settings(socket, Map.put(settings(socket.assigns.settings), "on_invalid", "continue"))

      {"on-invalid", "fail"} ->
        put_settings(socket, put_fail(settings(socket.assigns.settings)))

      {"on-invalid", ""} ->
        put_settings(socket, Map.delete(settings(socket.assigns.settings), "on_invalid"))

      {field, value} ->
        Logger.warning("ValidateEditor ignored a change of #{field} to #{inspect(value)}")
        {:noreply, socket}
    end
  end

  def handle_event("change", params, socket) do
    Logger.warning("ValidateEditor ignored a change of #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # One schema, or a schema per status (a response only).
  def handle_event("schema_mode", %{"mode" => mode}, socket) do
    settings = settings(socket.assigns.settings)

    case {mode, settings} do
      {"status", %{"schemas" => _}} ->
        {:noreply, socket}

      {"status", _one} ->
        schema = Map.get(settings, "schema", %{"type" => "object"})

        settings
        |> Map.delete("schema")
        |> Map.put("schemas", %{"default" => schema})
        |> then(&put_settings(assign(socket, :status_errors, %{}), &1))

      {"one", %{"schemas" => by_status}} ->
        schema = Map.get(by_status, "default") || by_status |> status_rows() |> first_schema()

        settings
        |> Map.delete("schemas")
        |> Map.put("schema", schema)
        |> then(&put_settings(assign(socket, :status_errors, %{}), &1))

      {"one", _one} ->
        {:noreply, socket}

      {other, _settings} ->
        Logger.warning("ValidateEditor ignored schema_mode #{inspect(other)}")
        {:noreply, socket}
    end
  end

  def handle_event("add_status", _params, socket) do
    settings = settings(socket.assigns.settings)

    case settings do
      %{"schemas" => %{"" => _}} ->
        {:noreply, socket}

      %{"schemas" => by_status} ->
        put_settings(
          socket,
          Map.put(settings, "schemas", Map.put(by_status, "", %{"type" => "object"}))
        )

      _one ->
        Logger.warning("ValidateEditor ignored add_status: the step has one schema")
        {:noreply, socket}
    end
  end

  def handle_event("remove_status", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)

    with %{"schemas" => by_status} <- settings,
         {index, ""} <- Integer.parse(row),
         {key, _schema} <- Enum.at(status_rows(by_status), index),
         true <- map_size(by_status) > 1 do
      socket
      |> assign(:status_errors, Map.delete(socket.assigns.status_errors, key))
      |> put_settings(Map.put(settings, "schemas", Map.delete(by_status, key)))
    else
      _not_removable ->
        Logger.warning("ValidateEditor ignored remove_status #{inspect(row)}")
        {:noreply, socket}
    end
  end

  # A To row's output or location.
  def handle_event("targets", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)

    case TargetList.changed(params, prefix, rows(settings), side(settings), Validate.outputs()) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning("ValidateEditor ignored a To row change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  def handle_event("add_target", _params, socket) do
    settings = settings(socket.assigns.settings)
    put_settings(socket, put_rows(settings, TargetList.add(rows(settings), Validate.outputs())))
  end

  def handle_event("remove_target", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)

    case TargetList.remove(rows(settings), row) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning("ValidateEditor ignored remove_target #{inspect(row)}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("ValidateEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # The pipeline editor hears of a change only when the settings changed.
  defp put_settings(socket, settings) do
    if settings == settings(socket.assigns.settings) do
      {:noreply, socket}
    else
      notify_step_settings_changed(socket.assigns, settings)
      {:noreply, assign(socket, :settings, settings)}
    end
  end

  # `<row>-key` renames a row's status; `<row>-schema` replaces its schema.
  defp status_change(socket, rest, value) do
    settings = settings(socket.assigns.settings)

    with %{"schemas" => by_status} <- settings,
         [_, row, field] <- Regex.run(~r/^(\d+)-(key|schema)$/, rest),
         {key, _schema} <- Enum.at(status_rows(by_status), String.to_integer(row)) do
      case field do
        "schema" ->
          {schema, parse_error} = parse(value)

          socket
          |> assign(:status_errors, put_error(socket.assigns.status_errors, key, parse_error))
          |> put_settings(Map.put(settings, "schemas", Map.put(by_status, key, schema)))

        "key" ->
          rename_status(socket, settings, by_status, key, String.trim(value))
      end
    else
      _other ->
        Logger.warning("ValidateEditor ignored a change of status-#{rest}")
        {:noreply, socket}
    end
  end

  # `<row>-version` writes a version into every reference of that row's
  # namespace.
  defp namespace_change(socket, rest, value) do
    settings = settings(socket.assigns.settings)

    with [_, row] <- Regex.run(~r/^(\d+)-version$/, rest),
         {namespace, _version} <- Enum.at(namespaces(settings), String.to_integer(row)) do
      put_settings(socket, put_namespace_version(settings, namespace, String.trim(value)))
    else
      _other ->
        Logger.warning("ValidateEditor ignored a change of namespace-#{rest}")
        {:noreply, socket}
    end
  end

  # The namespaces the schemas' `registry:` references name, sorted, each
  # with the version they read: a string, nil for none, or `:mixed` when
  # they name different ones.
  defp namespaces(settings) do
    settings
    |> schema_list()
    |> Enum.flat_map(&references/1)
    |> Enum.group_by(fn {namespace, _version} -> namespace end, fn {_ns, v} -> v end)
    |> Enum.map(fn {namespace, versions} ->
      case Enum.uniq(versions) do
        [version] -> {namespace, version}
        _several -> {namespace, :mixed}
      end
    end)
    |> Enum.sort()
  end

  defp schema_list(%{"schemas" => by_status}) when is_map(by_status),
    do: Enum.filter(Map.values(by_status), &is_map/1)

  defp schema_list(%{"schema" => %{} = schema}), do: [schema]
  defp schema_list(_settings), do: []

  defp references(%{"$ref" => "registry:" <> reference} = schema) do
    rest = schema |> Map.delete("$ref") |> references()

    case reference_parts(reference) do
      {namespace, _name, version} when is_binary(namespace) -> [{namespace, version} | rest]
      _no_namespace -> rest
    end
  end

  defp references(schema) when is_map(schema) do
    Enum.flat_map(schema, fn
      {key, _value} when key in @data_keywords -> []
      {key, named} when key in @named_keywords and is_map(named) -> named_references(named)
      {_key, value} -> references(value)
    end)
  end

  defp references(list) when is_list(list), do: Enum.flat_map(list, &references/1)
  defp references(_other), do: []

  defp named_references(named),
    do: Enum.flat_map(named, fn {_name, schema} -> references(schema) end)

  # `common/Health@^1.0` as its namespace (`common`, nil without a `/`),
  # its name and its version (nil without one).
  defp reference_parts(reference) do
    {name, version} =
      case String.split(reference, "@", parts: 2) do
        [name, version] -> {name, version}
        [name] -> {name, nil}
      end

    namespace =
      case String.split(name, "/") do
        [_alone] -> nil
        parts -> parts |> Enum.drop(-1) |> Enum.join("/")
      end

    {namespace, name, version}
  end

  defp put_namespace_version(settings, namespace, version) do
    version = if DefinitionVersion.draft?(version), do: nil, else: version
    rewrite = &rewrite(&1, namespace, version)

    case settings do
      %{"schemas" => by_status} when is_map(by_status) ->
        Map.put(
          settings,
          "schemas",
          Map.new(by_status, fn {key, schema} -> {key, rewrite.(schema)} end)
        )

      %{"schema" => %{} = schema} ->
        Map.put(settings, "schema", rewrite.(schema))

      _other ->
        settings
    end
  end

  defp rewrite(%{"$ref" => "registry:" <> reference} = schema, namespace, version) do
    schema = schema |> Map.delete("$ref") |> rewrite(namespace, version)

    case reference_parts(reference) do
      {^namespace, name, _old} ->
        Map.put(schema, "$ref", "registry:" <> name <> if(version, do: "@" <> version, else: ""))

      _other ->
        Map.put(schema, "$ref", "registry:" <> reference)
    end
  end

  defp rewrite(schema, namespace, version) when is_map(schema) do
    Map.new(schema, fn
      {key, value} when key in @data_keywords ->
        {key, value}

      {key, named} when key in @named_keywords and is_map(named) ->
        {key, Map.new(named, fn {name, sub} -> {name, rewrite(sub, namespace, version)} end)}

      {key, value} ->
        {key, rewrite(value, namespace, version)}
    end)
  end

  defp rewrite(list, namespace, version) when is_list(list),
    do: Enum.map(list, &rewrite(&1, namespace, version))

  defp rewrite(other, _namespace, _version), do: other

  defp rename_status(socket, _settings, _by_status, key, key), do: {:noreply, socket}

  defp rename_status(socket, settings, by_status, key, new_key) do
    if Map.has_key?(by_status, new_key) do
      errors = Map.put(socket.assigns.status_errors, key, "#{new_key} is already listed")
      {:noreply, assign(socket, :status_errors, errors)}
    else
      {schema, by_status} = Map.pop(by_status, key)
      {error, errors} = Map.pop(socket.assigns.status_errors, key)

      socket
      |> assign(:status_errors, put_error(errors, new_key, keep_parse_error(error)))
      |> put_settings(Map.put(settings, "schemas", Map.put(by_status, new_key, schema)))
    end
  end

  # A rename keeps a row's parse problem, not its "already listed".
  defp keep_parse_error("not JSON" <> _ = error), do: error
  defp keep_parse_error("the schema must be" <> _ = error), do: error
  defp keep_parse_error(_other), do: nil

  defp put_error(errors, key, nil), do: Map.delete(errors, key)
  defp put_error(errors, key, error), do: Map.put(errors, key, error)

  # Exact statuses, then classes, then `default`, then anything else (the
  # empty status of a new row last).
  defp status_rows(by_status) when is_map(by_status) do
    Enum.sort_by(by_status, fn {key, _schema} ->
      cond do
        key =~ ~r/^\d{3}$/ -> {0, key}
        key =~ ~r/^\dXX$/i -> {1, String.upcase(key)}
        String.downcase(key) == "default" -> {2, key}
        key == "" -> {4, key}
        true -> {3, key}
      end
    end)
  end

  defp status_rows(_other), do: []

  defp first_schema([{_key, schema} | _rest]), do: schema
  defp first_schema([]), do: %{"type" => "object"}

  # The schema as typed: a JSON object, or the text with what is wrong.
  defp parse(text) do
    case Jason.decode(text) do
      {:ok, %{} = schema} -> {schema, nil}
      {:ok, _other} -> {text, "the schema must be a JSON object"}
      {:error, %Jason.DecodeError{} = error} -> {text, "not JSON: " <> Exception.message(error)}
    end
  end

  # Only the keys the plugin reads, string keys; `on_invalid` only when it
  # is not the default, `targets` only when it has rows.
  defp settings(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    settings
    |> Map.take(["direction", "schema", "schemas", "on_invalid", "targets"])
    |> then(&if(&1["on_invalid"] == "fail", do: put_fail(&1), else: &1))
    |> put_rows(TargetList.rows(settings, Validate.outputs()))
  end

  defp settings(_settings), do: %{}

  # Fail is the default: stored as nothing, unless a Configuration step may
  # set `on_invalid`, where nothing means "From Configuration".
  defp put_fail(settings) do
    if ByMatch.configurable?(Validate, "on_invalid"),
      do: Map.put(settings, "on_invalid", "fail"),
      else: Map.delete(settings, "on_invalid")
  end

  defp on_invalid_default,
    do: if(ByMatch.configurable?(Validate, "on_invalid"), do: "", else: "fail")

  @on_invalid_labels %{"fail" => "fail the step", "continue" => "continue"}

  defp on_invalid_options(by_match) do
    case ByMatch.choice_label(by_match, "on_invalid", "fail the step", nil,
           labels: @on_invalid_labels
         ) do
      nil -> @on_invalid
      label -> [{label, ""} | @on_invalid]
    end
  end

  defp rows(settings), do: TargetList.rows(settings, Validate.outputs())

  defp put_rows(settings, []), do: Map.delete(settings, "targets")
  defp put_rows(settings, rows), do: Map.put(settings, "targets", rows)

  defp side(%{"direction" => "response"}), do: "response"
  # The own Implementation steps, which may write the response.
  defp side(%{"direction" => "answer"}), do: "answer"
  defp side(_settings), do: "request"

  defp schema_text(%{"schema" => %{} = schema}), do: Jason.encode!(schema, pretty: true)
  defp schema_text(%{"schema" => text}) when is_binary(text), do: text
  defp schema_text(_settings), do: ""

  defp text(%{} = schema), do: Jason.encode!(schema, pretty: true)
  defp text(text) when is_binary(text), do: text
  defp text(_other), do: ""

  # A row per namespace: its version as shown (nil for none or mixed), the
  # definition that holds it, and what the suggestions offer.
  defp namespace_rows(settings, definitions) do
    for {namespace, version} <- namespaces(settings) do
      definition = Enum.find(definitions, &(Map.get(&1, :namespace) == namespace))

      %{
        namespace: namespace,
        version: if(version == :mixed, do: nil, else: version),
        mixed?: version == :mixed,
        definition: definition,
        suggestions: DefinitionVersion.suggestions(DefinitionVersion.versions(definition))
      }
    end
  end

  @impl true
  def render(assigns) do
    # The From Configuration fields' context (`ByMatch.context/3`).
    assigns =
      assign(
        assigns,
        :by_match,
        ByMatch.context(Validate, assigns[:configured], assigns[:settings])
      )

    settings = settings(assigns.settings)

    assigns =
      assign(assigns,
        text: schema_text(settings),
        by_status?: Map.has_key?(settings, "schemas"),
        status_rows: status_rows(Map.get(settings, "schemas")),
        namespaces: namespace_rows(settings, assigns.api_definitions || []),
        on_invalid: Map.get(settings, "on_invalid", on_invalid_default()),
        on_invalid_options: on_invalid_options(assigns.by_match),
        on_invalid_title:
          ByMatch.title(assigns.by_match, "on_invalid",
            default: "fail the step",
            labels: @on_invalid_labels
          ),
        rows: rows(settings),
        side: side(settings),
        outputs: Validate.outputs(),
        location_hints:
          LocationPicker.hints(assigns.name_hints || %{}, assigns.json_paths || %{}),
        input_class: @input_class,
        row_input_class: @row_input_class,
        select_class: @select_class,
        placeholder: @placeholder
      )

    ~H"""
    <div id={@id} data-step-editor="validate" class="group/code">
      <.section_toggle id={@id}>Configuration</.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-2 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Checks the body of this section's message against a JSON Schema (2020-12 or draft 7, named by its $schema; none means draft 7). A body that does not match, is not JSON or could not be held fails with type validation and status 400 on a request, 502 on a response, which On error can answer with.
        </p>
        <div :if={@side == "response"}>
          <span
            id={"#{@prefix}-schema-mode-label"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            Schemas
          </span>
          <div
            class="alternera-segmented mt-1"
            role="radiogroup"
            aria-labelledby={"#{@prefix}-schema-mode-label"}
          >
            <button
              :for={{mode, label} <- [{"one", "One schema"}, {"status", "By status"}]}
              type="button"
              id={"#{@prefix}-schema-mode-#{mode}"}
              role="radio"
              aria-checked={to_string(@by_status? == (mode == "status"))}
              phx-click="schema_mode"
              phx-value-mode={mode}
              phx-target={@myself}
              disabled={@read_only}
              class="alternera-segment px-3"
            >
              {label}
            </button>
          </div>
          <p :if={@by_status?} class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            A status is exact (200), a class (4XX) or default. The exact status wins over its class, a class over default; a response whose status none covers is not checked.
          </p>
        </div>
        <div :if={@by_status?} id={"#{@prefix}-status-rows"} class="space-y-3">
          <div
            :for={{{key, schema}, row} <- Enum.with_index(@status_rows)}
            id={"#{@prefix}-status-#{row}"}
            class="space-y-1"
          >
            <div class="flex items-center gap-2">
              <label for={"#{@prefix}-status-#{row}-key"} class="sr-only">
                Status of row {row + 1}
              </label>
              <input
                type="text"
                id={"#{@prefix}-status-#{row}-key"}
                name={"#{@prefix}-status-#{row}-key"}
                value={key}
                placeholder="200, 4XX or default"
                phx-change="change"
                phx-debounce="400"
                phx-target={@myself}
                disabled={@read_only}
                class="alternera-input-sm w-40 font-mono"
              />
              <button
                :if={length(@status_rows) > 1 and not @read_only}
                type="button"
                id={"#{@prefix}-status-#{row}-remove"}
                phx-click="remove_status"
                phx-value-row={row}
                phx-target={@myself}
                aria-label={"Remove status #{key}"}
                class="ml-auto p-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
              >
                <.icon name="hero-trash" class="h-3 w-3" />
              </button>
            </div>
            <label for={"#{@prefix}-status-#{row}-schema"} class="sr-only">
              Schema for status {key}
            </label>
            <textarea
              id={"#{@prefix}-status-#{row}-schema"}
              name={"#{@prefix}-status-#{row}-schema"}
              rows="6"
              spellcheck="false"
              placeholder={@placeholder}
              phx-change="change"
              phx-debounce="400"
              phx-target={@myself}
              disabled={@read_only}
              class={@input_class}
            >{text(schema)}</textarea>
            <p
              :if={@status_errors[key]}
              id={"#{@prefix}-status-#{row}-error"}
              class="text-xs text-red-600 dark:text-red-400"
            >
              {@status_errors[key]}
            </p>
          </div>
          <button
            :if={not @read_only}
            type="button"
            id={"#{@prefix}-add-status"}
            phx-click="add_status"
            phx-target={@myself}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
          >
            <.icon name="hero-plus" class="w-3 h-3" /> Add status
          </button>
        </div>
        <label
          :if={not @by_status?}
          for={"#{@prefix}-schema"}
          class="block text-xs font-medium text-gray-700 dark:text-gray-300"
        >
          JSON Schema
        </label>
        <textarea
          :if={not @by_status?}
          id={"#{@prefix}-schema"}
          name={"#{@prefix}-schema"}
          rows="8"
          spellcheck="false"
          placeholder={@placeholder}
          phx-change="change"
          phx-debounce="400"
          phx-target={@myself}
          disabled={@read_only}
          class={@input_class}
        >{@text}</textarea>
        <p
          :if={@parse_error && not @by_status?}
          id={"#{@prefix}-schema-error"}
          class="text-xs text-red-600 dark:text-red-400"
        >
          {@parse_error}
        </p>

        <div :if={@namespaces != []} id={"#{@prefix}-schema-versions"}>
          <span class="block text-xs font-medium text-gray-700 dark:text-gray-300">
            Schema versions
          </span>
          <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            The release of each namespace the registry: references read, written into each reference (@^1.0). Draft, or none, reads the stored schemas.
          </p>
          <div
            :for={{row, index} <- Enum.with_index(@namespaces)}
            id={"#{@prefix}-namespace-#{index}"}
            class="mt-2"
          >
            <div class="flex items-center gap-2">
              <label
                for={"#{@prefix}-namespace-#{index}-version"}
                class="w-32 truncate font-mono text-xs text-gray-700 dark:text-gray-200"
                title={row.namespace}
              >
                {row.namespace}
              </label>
              <.suggest_input
                id={"#{@prefix}-namespace-#{index}-version"}
                name={"#{@prefix}-namespace-#{index}-version"}
                value={row.version}
                suggestions={row.suggestions}
                placeholder={if(row.mixed?, do: "several", else: "draft")}
                spellcheck="false"
                phx-change="change"
                phx-debounce="300"
                phx-target={@myself}
                disabled={@read_only}
                class="alternera-input-sm w-48 font-mono"
              />
            </div>
            <p
              :if={row.mixed?}
              id={"#{@prefix}-namespace-#{index}-mixed"}
              class="mt-1 text-xs text-gray-500 dark:text-gray-300"
            >
              The references name different versions; one typed here replaces them all.
            </p>
            <DefinitionVersion.hints
              :if={not row.mixed?}
              id={"#{@prefix}-namespace-#{index}"}
              definition={row.definition}
              version={row.version}
            />
            <p
              :if={is_nil(row.definition) && @api_definitions != []}
              id={"#{@prefix}-namespace-#{index}-missing"}
              class="mt-1 text-xs text-red-600 dark:text-red-400"
            >
              No API definition has the namespace {row.namespace}.
            </p>
          </div>
        </div>

        <div>
          <label
            for={"#{@prefix}-on-invalid"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            On mismatch
          </label>
          <select
            id={"#{@prefix}-on-invalid"}
            name={"#{@prefix}-on-invalid"}
            phx-change="change"
            phx-target={@myself}
            class={@select_class}
            title={@on_invalid_title}
          >
            {Phoenix.HTML.Form.options_for_select(@on_invalid_options, @on_invalid)}
          </select>
          <p id={"#{@prefix}-on-invalid-help"} class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            Continue does not fail the step on a mismatch: it writes Valid (false) and Errors where the To rows say, for later steps to read. A match writes Valid true and no errors either way.
          </p>
        </div>

        <TargetList.list
          prefix={@prefix}
          rows={@rows}
          outputs={@outputs}
          side={@side}
          errors={@errors}
          hints={@location_hints}
          target={@myself}
          input_class={@row_input_class}
          select_class={@select_class}
        />
      </div>
    </div>
    """
  end
end
