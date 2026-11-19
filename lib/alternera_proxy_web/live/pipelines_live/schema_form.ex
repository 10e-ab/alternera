defmodule AlterneraProxyWeb.PipelinesLive.SchemaForm do
  @moduledoc """
  A stored JSON Schema's form (`AlterneraProxy.Pipelines.Schema`), drawn by
  the Workbench's schema editor (`Workbench.SchemaItem`), and the pieces an
  API definition's Schemas sub-tab (`Workbench.ApiDefinitionItem`) lists
  them with (`list_in_namespace/3`, `uses_list/1`, `label_pills/1`).

  It holds the fields and the writes: the form's params
  (`blank_params/0`, `params_of/1`), the labels rows (`labels_from_params/2`,
  `new_label_from_params/1`, `put_label/2`), `save/6`, which creates or
  updates the schema from its YAML text as the user (the resource reads the
  text, `Pipelines.YamlSource.Change`), `delete/3`, `convert_json/2` (the
  editor's paste of JSON) and `source_diagnostics/2` (the text's YAML
  problems, marked in the editor as it is typed, read in a task by
  `check_source/4`), and `fields/1`,
  the form's inputs, which each caller wraps in its own `<.form>`. Every id
  in `fields/1` starts with `dom_prefix` (the Workbench pane's,
  `Workbench.dom_prefix/1`), so a tab in each pane has ids, and code
  editors, of its own. A new schema made from a definition has its
  `namespace` fixed: the user types the short name, and `full_name/2`
  puts the namespace before it.

  Every write tells the pages listing the tenant's schemas, whoever makes
  it (`SchemaRegistry.saved/1`), and they read their list again.
  """
  use AlterneraProxyWeb, :html

  require Logger
  require Ash.Query
  require Phoenix.LiveView

  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.Pipelines.YamlSource
  alias AlterneraProxy.YamlFormat
  alias AlterneraProxy.YamlText
  alias AlterneraProxyWeb.Components.EditorFind

  @log "[PipelinesLive.SchemaForm]"

  @form_fields ~w(name description source labels)a

  @default_source """
  $schema: https://json-schema.org/draft/2020-12/schema
  type: object
  """

  ## Params

  @doc "A new schema's form: no name, an object schema in 2020-12."
  def blank_params do
    %{"name" => "", "description" => "", "source" => @default_source}
  end

  @doc """
  A saved schema's form, its YAML text as written (one written from the
  body for a schema saved without a text).
  """
  def params_of(%Schema{} = schema) do
    %{
      "name" => schema.name,
      "description" => schema.description || "",
      "source" => schema.source
    }
  end

  @doc "The new label row, empty."
  def empty_new_label, do: %{"key" => "", "value" => ""}

  @doc """
  The label rows as the form posts them: `label_keys` (hidden) and
  `label_values`, by row. A form with no rows posts neither, and the labels
  are then `drawn`, the ones last drawn.
  """
  def labels_from_params(%{"label_keys" => keys} = params, _drawn) when is_map(keys) do
    values = Map.get(params, "label_values") || %{}
    Map.new(keys, fn {row, key} -> {key, Map.get(values, row, "")} end)
  end

  def labels_from_params(_params, drawn), do: drawn

  @doc "The new row's pair as posted."
  def new_label_from_params(%{"new_label" => %{} = pair}) do
    %{"key" => pair["key"] || "", "value" => pair["value"] || ""}
  end

  def new_label_from_params(_params), do: empty_new_label()

  @doc "`labels` with the pair added, replacing one with its key; a blank key adds nothing."
  def put_label(labels, %{"key" => key, "value" => value}) do
    case String.trim(key) do
      "" -> labels
      key -> Map.put(labels, key, value)
    end
  end

  ## Writes

  @doc """
  Creates the schema (`editing` nil or `:new`) or updates it from the form's
  `params` and `labels`, as `user` in `tenant_id`: the text goes as
  `source`, which the resource reads (YAML, or JSON it turns into YAML).
  `{:error, field_errors, other}` when the resource refuses (a text that
  does not read is an error on `:source`): the errors for the form's
  fields, and one sentence for the rest (or nil).
  """
  @spec save(Schema.t() | :new | nil, map(), map(), String.t(), term(), String.t()) ::
          {:ok, Schema.t()} | {:error, keyword(), String.t() | nil}
  def save(editing, params, labels, tenant_id, user, source) do
    description = blank_nil(params["description"])
    text = params["source"] || ""

    case write(editing, params, description, text, labels, tenant_id, user) do
      {:ok, schema} ->
        Logger.info(
          "#{@log} #{source}: schema #{schema.name} of tenant #{tenant_id} saved at " <>
            "revision #{schema.revision} by #{user_id(user)}"
        )

        {:ok, schema}

      {:error, error} ->
        Logger.error(
          "#{@log} #{source}: schema #{inspect(name_of(editing, params))} of tenant " <>
            "#{tenant_id} not saved for #{user_id(user)}: #{inspect(error)}"
        )

        {field_errors, other} = split_errors(error)
        {:error, field_errors, other}
    end
  end

  defp write(%Schema{} = schema, _params, description, text, labels, tenant_id, user) do
    # The updated_at the form was opened with: a save made elsewhere since
    # refuses this one rather than be written over (`LockedSave`).
    Schema.update(
      schema,
      %{
        description: description,
        source: text,
        labels: labels,
        expected_updated_at: schema.updated_at
      },
      actor: user,
      tenant: tenant_id
    )
  end

  defp write(_new, params, description, text, labels, tenant_id, user) do
    Schema.create(
      %{
        tenant_id: tenant_id,
        name: String.trim(params["name"] || ""),
        description: description,
        source: text,
        labels: labels
      },
      actor: user,
      tenant: tenant_id
    )
  end

  defp name_of(%Schema{name: name}, _params), do: name
  defp name_of(_new, params), do: params["name"]

  ## The editor's text

  @doc """
  A pasted JSON text as YAML, for the code editor (`data-paste-json`):
  `%{yaml: text}`, keys in the JSON's order, or `%{error: message}`
  (logged), on which the editor pastes the text as it is. `source` names
  the caller in the log.
  """
  @spec convert_json(String.t(), String.t()) :: %{yaml: String.t()} | %{error: String.t()}
  def convert_json(text, source) when is_binary(text) do
    case YamlSource.from_json(text) do
      {:ok, yaml} ->
        %{yaml: yaml}

      {:error, message} ->
        Logger.warning("#{@log} #{source}: pasted JSON not converted to YAML: #{message}")
        %{error: message}
    end
  end

  @doc """
  A YAML text formatted for the code editor's Format button
  (`data-format-yaml`, `AlterneraProxy.YamlFormat`): `%{text: formatted}`,
  or `%{error: "invalid" | "changed" | "too_large" | "failed"}`, on which
  the editor leaves the text as it is and says why. `source` names the caller in the
  log.
  """
  @spec format_yaml(String.t(), String.t()) :: %{text: String.t()} | %{error: String.t()}
  def format_yaml(text, source) when is_binary(text) do
    case YamlFormat.format(text) do
      {:ok, formatted} ->
        %{text: formatted}

      {:error, reason} ->
        Logger.warning("#{@log} #{source}: YAML not formatted: #{reason}")
        %{error: Atom.to_string(reason)}
    end
  end

  @doc """
  The Format button over a YAML text's editor (`textarea`, the textarea's
  id): it sends "code-editor:format" to the editor, which asks the server
  (`data-format-yaml`).
  """
  attr :id, :string, required: true
  attr :textarea, :string, required: true
  attr :title, :string, required: true

  def format_button(assigns) do
    ~H"""
    <.alternera_button
      id={@id}
      variant="outline"
      size="xs"
      phx-click={JS.dispatch("code-editor:format", to: "#" <> @textarea)}
      title={@title}
    >
      <.icon name="hero-sparkles" class="w-3 h-3 mr-1" /> Format
    </.alternera_button>
    """
  end

  @doc """
  The lines under a YAML text's editor that say why Format left it as it
  is, hidden until the editor shows one (`data-format-error`,
  `data-format-changed`, `data-format-too-large`, `data-format-failed`:
  `<prefix>-format-error`, `-format-changed`, `-format-too-large`,
  `-format-failed`).
  """
  attr :prefix, :string, required: true

  def format_notes(assigns) do
    ~H"""
    <p id={@prefix <> "-format-error"} hidden class="mt-1 text-xs text-amber-700 dark:text-amber-300">
      {YamlFormat.message(:invalid)}
    </p>
    <p
      id={@prefix <> "-format-changed"}
      hidden
      class="mt-1 text-xs text-amber-700 dark:text-amber-300"
    >
      {YamlFormat.message(:changed)}
    </p>
    <p
      id={@prefix <> "-format-too-large"}
      hidden
      class="mt-1 text-xs text-amber-700 dark:text-amber-300"
    >
      {YamlFormat.message(:too_large)}
    </p>
    <p id={@prefix <> "-format-failed"} hidden class="mt-1 text-xs text-amber-700 dark:text-amber-300">
      {YamlFormat.message(:failed)}
    </p>
    """
  end

  @doc """
  Why a YAML text does not read, as the editor marks it
  (`[%{line, severity, message}]`, the hook's `setDiagnosticsList`): none
  when it reads. `noun` names the document ("schema", "document"). A key
  written twice in any map, or one that is a list or a map, is marked too:
  the save refuses it (`YamlSource.keys_problem/1`).
  """
  @spec source_diagnostics(String.t() | nil, String.t()) :: [YamlText.diagnostic()]
  def source_diagnostics(text, noun \\ "schema")

  def source_diagnostics(text, noun) when is_binary(text) do
    with {:ok, _map} <- YamlText.read(text, noun: noun, example: example(noun)),
         {line, message} <- YamlSource.keys_problem(text) do
      [%{line: line, severity: "error", message: message}]
    else
      {:error, diagnostics} -> diagnostics
      _none -> []
    end
  end

  def source_diagnostics(_text, _noun), do: []

  @doc """
  `socket` checking the text for its YAML problems (`source_diagnostics/2`)
  in a task, as reading a long text takes a while: the answer comes to the
  caller's `handle_async/3` under `{:source_diagnostics, id}`, which hands
  it to `push_diagnostics/3`. A check still running for the same editor is
  stopped first, its text already out of date.
  """
  @spec check_source(Phoenix.LiveView.Socket.t(), String.t(), String.t() | nil, String.t()) ::
          Phoenix.LiveView.Socket.t()
  def check_source(socket, id, text, noun \\ "schema") do
    key = {:source_diagnostics, id}

    socket
    |> Phoenix.LiveView.cancel_async(key)
    |> Phoenix.LiveView.start_async(key, fn -> source_diagnostics(text, noun) end)
  end

  @doc """
  `socket` with a `check_source/4` answer pushed to the code editor whose
  textarea is `id` (the LuaEditor hook's "lua_editor:diagnostics"); an
  empty list clears its marks. A check that crashed is logged and leaves
  the marks as they were.
  """
  @spec push_diagnostics(Phoenix.LiveView.Socket.t(), String.t(), {:ok, list()} | {:exit, term()}) ::
          Phoenix.LiveView.Socket.t()
  def push_diagnostics(socket, id, {:ok, diagnostics}) do
    Phoenix.LiveView.push_event(socket, "lua_editor:diagnostics", %{
      id: id,
      diagnostics: diagnostics
    })
  end

  def push_diagnostics(socket, id, {:exit, reason}) do
    Logger.error("#{@log} The YAML check of #{id} failed: #{inspect(reason)}")
    socket
  end

  defp example("schema"), do: "type: object, properties: …"
  defp example(_document), do: "openapi: 3.1.0, info: …, paths: …"

  @doc """
  Deletes the schema as `user`. The resource refuses while anything refers
  to it; the message is the refusal's own sentences ("Order is in use by
  Orders (step check)").
  """
  @spec delete(Schema.t(), String.t(), term(), String.t()) :: :ok | {:error, String.t()}
  def delete(%Schema{} = schema, tenant_id, user, source) do
    case destroyed(Schema.destroy(schema, actor: user, tenant: tenant_id)) do
      :ok ->
        Logger.info(
          "#{@log} #{source}: schema #{schema.name} of tenant #{tenant_id} deleted by #{user_id(user)}"
        )

        :ok

      {:error, error} ->
        Logger.error(
          "#{@log} #{source}: schema #{schema.name} of tenant #{tenant_id} not deleted for " <>
            "#{user_id(user)}: #{inspect(error)}"
        )

        {:error, "#{schema.name} was not deleted: " <> messages(error)}
    end
  end

  defp destroyed(:ok), do: :ok
  defp destroyed({:ok, _record}), do: :ok
  defp destroyed({:error, error}), do: {:error, error}

  # Field errors for the form's fields, and one sentence for the rest (a
  # denial, a failure that names no field).
  defp split_errors(%Ash.Error.Invalid{errors: errors}) do
    {fields, rest} =
      Enum.reduce(errors, {[], []}, fn error, {fields, rest} ->
        case error_field(error) do
          nil -> {fields, [error | rest]}
          field -> {[{field, {ErrorMessage.field_message(error), []}} | fields], rest}
        end
      end)

    other =
      case Enum.reverse(rest) do
        [] -> nil
        rest -> Enum.map_join(rest, "; ", &ErrorMessage.human/1)
      end

    {Enum.reverse(fields), other}
  end

  defp split_errors(error), do: {[], ErrorMessage.human(error)}

  defp error_field(%{field: field}) when field in @form_fields, do: field
  defp error_field(%{fields: [field | _]}) when field in @form_fields, do: field
  defp error_field(_error), do: nil

  defp messages(%Ash.Error.Invalid{errors: [_ | _] = errors}),
    do: Enum.map_join(errors, "; ", &ErrorMessage.field_message/1)

  defp messages(error), do: ErrorMessage.human(error)

  defp blank_nil(nil), do: nil

  defp blank_nil(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp user_id(%{id: id}), do: id
  defp user_id(_user), do: "nobody"

  ## Reading

  @doc "The names of `tenant_id`'s schemas, read as `user`; none when the read fails (logged)."
  @spec names(String.t(), term()) :: [String.t()]
  def names(tenant_id, user) do
    case Schema.list_for_tenant(tenant_id, actor: user, tenant: tenant_id) do
      {:ok, schemas} ->
        Enum.map(schemas, & &1.name)

      {:error, error} ->
        Logger.error(
          "#{@log} schema names of tenant #{tenant_id} not read for #{user_id(user)}: #{inspect(error)}"
        )

        []
    end
  end

  @doc """
  The schemas directly under `namespace` (the ones its API definition owns,
  `ApiDefinitions.schema_names/2`), read as `user`, sorted by name; none
  when the read fails (logged).
  """
  @spec list_in_namespace(String.t(), String.t(), term()) :: {:ok, [Schema.t()]} | :error
  def list_in_namespace(tenant_id, namespace, user) do
    case ApiDefinitions.schema_names(tenant_id, namespace) do
      [] ->
        {:ok, []}

      names ->
        Schema
        |> Ash.Query.filter(tenant_id == ^tenant_id and name in ^names)
        |> Ash.Query.sort(:name)
        |> Ash.read(actor: user, tenant: tenant_id)
        |> case do
          {:ok, schemas} ->
            {:ok, schemas}

          {:error, error} ->
            Logger.error(
              "#{@log} schemas under #{namespace} of tenant #{tenant_id} not read for " <>
                "#{user_id(user)}: #{inspect(error)}"
            )

            :error
        end
    end
  end

  @doc """
  The API definition that owns schemas named under `namespace`, read as
  `user`: `{:ok, definition}`, `{:ok, nil}` when the namespace has none (or
  `namespace` is nil, a name stored before names took one), or `:error`
  (logged).
  """
  @spec owner(String.t() | nil, String.t(), term()) :: {:ok, ApiDefinition.t() | nil} | :error
  def owner(nil, _tenant_id, _user), do: {:ok, nil}

  def owner(namespace, tenant_id, user) do
    ApiDefinition
    |> Ash.Query.filter(tenant_id == ^tenant_id and namespace == ^namespace)
    |> Ash.read_one(actor: user, tenant: tenant_id)
    |> case do
      {:ok, definition} ->
        {:ok, definition}

      {:error, error} ->
        Logger.error(
          "#{@log} the API definition of namespace #{namespace} in tenant #{tenant_id} not " <>
            "read for #{user_id(user)}: #{inspect(error)}"
        )

        :error
    end
  end

  @doc """
  A new schema's whole name: `namespace/<short>` when the form has its
  namespace fixed, else what was typed. Blank stays blank.
  """
  @spec full_name(String.t() | nil, String.t() | nil) :: String.t()
  def full_name(namespace, typed) do
    case {namespace, String.trim(typed || "")} do
      {_namespace, ""} -> ""
      {nil, name} -> name
      {namespace, name} -> namespace <> "/" <> name
    end
  end

  @doc "`name` without its namespace (`Order` for `orders/Order`)."
  @spec short_name(String.t()) :: String.t()
  def short_name(name), do: name |> String.split("/") |> List.last()

  @doc "`tenant_id`'s schema `id`, read as `user`: `{:error, :not_found}` when there is none."
  @spec get(String.t(), String.t(), term()) :: {:ok, Schema.t()} | {:error, term()}
  def get(id, tenant_id, user) do
    Schema
    |> Ash.Query.filter(id == ^id and tenant_id == ^tenant_id)
    |> Ash.read_one(actor: user, tenant: tenant_id)
    |> case do
      {:ok, nil} -> {:error, :not_found}
      other -> other
    end
  end

  ## Template helpers

  @doc ~S(The reference a step pastes: `{"$ref": "registry:<name>"}`.)
  def ref_text(name), do: ~s({"$ref": "registry:#{name}"})

  # The name the form is for: the saved one, or the one typed (under the
  # fixed namespace, when there is one).
  defp form_name(%Schema{name: name}, _form, _namespace), do: name

  defp form_name(_new, form, namespace) do
    case full_name(namespace, form[:name].value) do
      "" -> full_name(namespace, "<name>")
      name -> name
    end
  end

  # The names a text's `$ref` may take: the tenant's schemas and the one
  # being written (a schema may refer to itself).
  defp ref_names(names, editing, form, namespace) do
    own =
      case editing do
        %Schema{name: name} -> name
        _new -> full_name(namespace, form[:name].value)
      end

    names
    |> then(&if(own != "", do: [own | &1], else: &1))
    |> Enum.uniq()
    |> Enum.sort()
  end

  # A field's errors as text, as `<.input>` shows them.
  defp field_messages(field) do
    Enum.map(field.errors, fn {message, opts} ->
      Enum.reduce(opts, message, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", fn _ -> to_string(value) end)
      end)
    end)
  end

  ## The form's inputs

  attr :form, Phoenix.HTML.Form, required: true
  attr :editing, :any, required: true, doc: "the schema, or `:new`"
  attr :labels, :map, required: true
  attr :new_label, :map, required: true
  attr :names, :list, required: true, doc: "the tenant's schema names, for the text's `$ref`s"
  attr :form_error, :string, default: nil
  attr :dom_prefix, :string, default: ""
  attr :target, :any, required: true

  attr :namespace, :string,
    default: nil,
    doc: "a new schema's fixed namespace: the name field takes the short name after it"

  attr :fill, :boolean,
    default: false,
    doc:
      "the text's code editor takes the height its parent's flex column leaves " <>
        "(`data-fill` on the LuaEditor textarea; the Workbench's editor)"

  slot :lead,
    doc:
      "what goes first on a saved schema's line of facts (its API definition); " <>
        "a new schema's goes above the form"

  @doc """
  The form's inputs: the error callout, the name (on New only) and the
  reference, the description, the labels rows and the text's code editor.
  A saved schema's facts take one line: `lead`, its revision and its
  reference (its name is the tab's title). The labels rows send
  `add_label` and `remove_label` to `target`.
  """
  def fields(assigns) do
    ~H"""
    <.callout :if={@form_error} id={@dom_prefix <> "pipelines-schema-form-error"} kind={:error}>
      {@form_error}
    </.callout>

    <%= cond do %>
      <% @editing == :new and is_binary(@namespace) -> %>
        <div>
          <label
            for={@dom_prefix <> "pipelines-schema-name"}
            class="block text-sm font-medium text-gray-700 dark:text-gray-200"
          >
            Name
          </label>
          <div class="mt-2 flex items-center gap-1">
            <span
              id={@dom_prefix <> "pipelines-schema-namespace"}
              class="font-mono text-sm text-gray-500 dark:text-gray-300 shrink-0"
            >
              {@namespace}/
            </span>
            <input
              type="text"
              id={@dom_prefix <> "pipelines-schema-name"}
              name={@form[:name].name}
              value={@form[:name].value}
              placeholder="Order"
              autocomplete="off"
              class={[
                "alternera-input flex-1 min-w-0 font-mono",
                @form[:name].errors != [] && "alternera-input-error"
              ]}
            />
          </div>
          <.error :for={message <- field_messages(@form[:name])}>{message}</.error>
        </div>
      <% @editing == :new -> %>
        <.input
          field={@form[:name]}
          id={@dom_prefix <> "pipelines-schema-name"}
          type="text"
          label="Name"
          placeholder="orders/Order"
          class="mt-2 block w-full font-mono"
          autocomplete="off"
        />
      <% true -> %>
        <%!-- Saved: the name is the tab's title, the rest the line below. --%>
    <% end %>

    <%!-- A saved schema: one line, `lead` (its API definition), its
         revision and its reference. --%>
    <div
      id={@dom_prefix <> "pipelines-schema-facts"}
      class="flex flex-wrap items-center gap-x-2 gap-y-1 text-sm text-gray-500 dark:text-gray-300"
    >
      <%= if @editing != :new do %>
        {render_slot(@lead)}
        <span aria-hidden="true">·</span>
        <span id={@dom_prefix <> "pipelines-schema-revision"}>revision {@editing.revision}</span>
        <span aria-hidden="true">·</span>
      <% end %>
      <span>Refer to it as</span>
      <code
        id={@dom_prefix <> "pipelines-schema-ref"}
        class="font-mono text-xs text-gray-900 dark:text-gray-100"
      >
        {ref_text(form_name(@editing, @form, @namespace))}
      </code>
      <.copy_button
        id={@dom_prefix <> "pipelines-schema-ref-copy"}
        text={ref_text(form_name(@editing, @form, @namespace))}
        size={:sm}
      />
    </div>

    <.input
      field={@form[:description]}
      id={@dom_prefix <> "pipelines-schema-description"}
      type="text"
      label="Description"
    />

    <%!-- Labels: the pipeline editor's rows. Each row posts its key
         (hidden) and value by index; a key is free text, so the ids
         count rather than name the label. --%>
    <div
      id={@dom_prefix <> "pipelines-schema-labels"}
      class="border-t border-gray-200 dark:border-gray-700 pt-4"
    >
      <div class="flex items-center justify-between mb-3">
        <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300">
          Labels
        </h3>
        <span class="text-xs text-gray-500 dark:text-gray-300">
          Key-value pairs to organize schemas
        </span>
      </div>

      <div class="space-y-2">
        <div
          :for={{{key, value}, index} <- Enum.with_index(Enum.sort(@labels))}
          id={@dom_prefix <> "pipelines-schema-label-#{index}"}
          class="alternera-field-group relative flex items-center gap-2"
        >
          <input type="hidden" name={"label_keys[#{index}]"} value={key} />
          <label
            for={@dom_prefix <> "pipelines-schema-label-value-#{index}"}
            class="text-sm font-medium text-gray-700 dark:text-gray-300 min-w-0 flex-shrink-0"
          >
            {key}:
          </label>
          <input
            type="text"
            id={@dom_prefix <> "pipelines-schema-label-value-#{index}"}
            name={"label_values[#{index}]"}
            value={value}
            phx-debounce="300"
            class="alternera-input-sm flex-1"
          />
          <button
            type="button"
            id={@dom_prefix <> "pipelines-schema-label-remove-#{index}"}
            phx-click="remove_label"
            phx-value-key={key}
            phx-target={@target}
            class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300 flex-shrink-0"
            aria-label={"Remove label #{key}"}
          >
            <.icon name="hero-trash" class="h-3 w-3" />
          </button>
        </div>

        <div class="flex items-center gap-2">
          <input
            type="text"
            id={@dom_prefix <> "pipelines-schema-new-label-key"}
            name="new_label[key]"
            value={@new_label["key"]}
            placeholder="Key (e.g., env)"
            aria-label="New label's key"
            autocomplete="off"
            class="alternera-input-sm flex-1 min-w-0"
          />
          <input
            type="text"
            id={@dom_prefix <> "pipelines-schema-new-label-value"}
            name="new_label[value]"
            value={@new_label["value"]}
            placeholder="Value (e.g., prod)"
            aria-label="New label's value"
            autocomplete="off"
            class="alternera-input-sm flex-1 min-w-0"
          />
          <button
            type="button"
            id={@dom_prefix <> "pipelines-schema-add-label"}
            phx-click="add_label"
            phx-target={@target}
            class="alternera-btn alternera-btn-primary alternera-btn-sm flex-shrink-0"
          >
            <.icon name="hero-plus" class="w-3 h-3 mr-1" /> Add
          </button>
        </div>
        <.error :for={{message, _opts} <- Keyword.get_values(@form.errors, :labels)}>
          {message}
        </.error>
      </div>
    </div>

    <div
      id={@dom_prefix <> "pipelines-schema-body-block"}
      class={@fill && "flex flex-1 flex-col"}
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <label
          id={@dom_prefix <> "pipelines-schema-body-label"}
          for={@dom_prefix <> "pipelines-schema-body"}
          class="block text-sm font-medium text-gray-700 dark:text-gray-200"
        >
          JSON Schema (YAML)
        </label>
        <div class="flex items-center gap-1">
          <.format_button
            id={@dom_prefix <> "pipelines-schema-body-format"}
            textarea={@dom_prefix <> "pipelines-schema-body"}
            title="Format the schema's YAML, comments kept"
          />
          <EditorFind.editor_find
            id={@dom_prefix <> "pipelines-schema-body-find"}
            target_id={@dom_prefix <> "pipelines-schema-body"}
            placeholder="Find in schema"
          />
        </div>
      </div>
      <p class="text-xs text-gray-500 dark:text-gray-300">
        Kept as written, comments included. JSON pasted in is turned into YAML.
      </p>
      <%!-- The code editor (LuaEditor in its json_schema_yaml language,
        CodeMirror) draws into this element and hides the textarea,
        which stays the form's field: keywords, types, formats and
        registry names completed, keyword docs on hover, problems
        marked as they are typed, and the server's word on YAML that
        does not read ("lua_editor:diagnostics"). data-fields is the
        names a $ref may take: the tenant's schemas and this one's own.
        data-paste-json: JSON pasted in goes to the server's
        "convert_json" and comes back as YAML. --%>
      <div
        id={@dom_prefix <> "pipelines-schema-body-cm"}
        class={["mt-2", @fill && "min-h-96 flex-1 basis-0"]}
        phx-update="ignore"
      >
      </div>
      <textarea
        id={@dom_prefix <> "pipelines-schema-body"}
        name={@form[:source].name}
        rows="16"
        spellcheck="false"
        phx-hook="LuaEditor"
        data-language="json_schema_yaml"
        data-paste-json="convert_json"
        data-format-yaml="format_yaml"
        data-format-error={@dom_prefix <> "pipelines-schema-body-format-error"}
        data-format-changed={@dom_prefix <> "pipelines-schema-body-format-changed"}
        data-format-too-large={@dom_prefix <> "pipelines-schema-body-format-too-large"}
        data-format-failed={@dom_prefix <> "pipelines-schema-body-format-failed"}
        data-find="true"
        data-fields={Jason.encode!(ref_names(@names, @editing, @form, @namespace))}
        data-editor-parent={@dom_prefix <> "pipelines-schema-body-cm"}
        data-editor-src={~p"/assets/js/lua_editor.js"}
        data-labelled-by={@dom_prefix <> "pipelines-schema-body-label"}
        data-read-only="false"
        data-fill={@fill && "true"}
        class={[
          "alternera-input mt-2 block w-full font-mono text-xs",
          @form[:source].errors != [] && "alternera-input-error"
        ]}
      >{Phoenix.HTML.Form.normalize_value("textarea", @form[:source].value)}</textarea>
      <.format_notes prefix={@dom_prefix <> "pipelines-schema-body"} />
      <.error :for={message <- field_messages(@form[:source])}>{message}</.error>
    </div>
    """
  end

  ## The pieces a list of schemas draws

  attr :uses, :any,
    required: true,
    doc: "`:unknown`, or the schema's uses (`SchemaRegistry.UsedBy`)"

  @doc """
  What refers to a schema (`SchemaRegistry.UsedBy.all/1`): steps and
  parameters of stored pipelines, each linked to its pipeline's flow, API
  definitions, other schemas, tests (linked to their editor) and pipeline
  tests (linked to their pipeline's flow); `?` when the uses could not be read.
  """
  def uses_list(assigns) do
    ~H"""
    <%= case @uses do %>
      <% :unknown -> %>
        <span class="text-gray-500 dark:text-gray-300" title="The uses could not be read">
          ?
        </span>
      <% [] -> %>
        <span class="text-gray-500 dark:text-gray-300">Nothing</span>
      <% uses -> %>
        <ul class="space-y-0.5">
          <li :for={use <- uses} class="text-xs">
            <%= cond do %>
              <% use.kind == :test -> %>
                <span class="text-gray-500 dark:text-gray-300">test</span>
                <.link
                  navigate={~p"/tests/#{use.test_id}/edit"}
                  class="text-blue-700 dark:text-blue-300 hover:underline"
                >
                  {use.test_name}
                </.link>
              <% use.kind == :pipeline_test -> %>
                <.link
                  navigate={~p"/pipelines/#{use.pipeline_id}/flow"}
                  class="text-blue-700 dark:text-blue-300 hover:underline"
                >
                  {use.pipeline_name || "pipeline"}
                </.link>
                <span class="text-gray-500 dark:text-gray-300">test {use.test_name}</span>
              <% use.kind in [:step, :parameter] -> %>
                <.link
                  navigate={~p"/pipelines/#{use.pipeline_id}/flow"}
                  class="text-blue-700 dark:text-blue-300 hover:underline"
                >
                  {use.pipeline_name}
                </.link>
                <span class="text-gray-500 dark:text-gray-300">
                  {if use.kind == :step,
                    do: "step #{use.step}",
                    else: "parameter #{use.parameter}"}
                </span>
              <% true -> %>
                <span class="text-gray-500 dark:text-gray-300">
                  {if use.kind == :definition, do: "API definition", else: "schema"}
                </span>
                <span class="font-mono">
                  {if use.kind == :definition, do: use.definition_name, else: use.name}
                </span>
            <% end %>
          </li>
        </ul>
    <% end %>
    """
  end

  attr :id, :string, required: true
  attr :labels, :map, required: true, doc: "the schema's labels"

  @doc "A schema's labels as `key: value` badges, in key order."
  def label_pills(assigns) do
    assigns = assign(assigns, :pairs, Enum.sort(assigns.labels || %{}))

    ~H"""
    <div :if={@pairs != []} id={@id} class="flex flex-wrap items-center gap-1">
      <.alternera_badge
        :for={{key, value} <- @pairs}
        color="indigo"
        variant="small"
        title={"#{key}: #{value}"}
        class="max-w-[14rem] truncate"
      >
        <span class="opacity-70">{key}:</span> {value}
      </.alternera_badge>
    </div>
    """
  end
end
