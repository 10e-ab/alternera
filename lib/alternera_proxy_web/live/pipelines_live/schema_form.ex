defmodule AlterneraProxyWeb.PipelinesLive.SchemaForm do
  @moduledoc """
  A stored JSON Schema's form (`AlterneraProxy.Pipelines.Schema`), shared by
  the Schemas tab's modal (`PipelinesLive.SchemasTab`, the Workbench
  switched off) and the Workbench's schema editor (`Workbench.SchemaItem`),
  as `TenantShow.ReverseSiteForm` is by the Sites page and
  `Workbench.ReverseSiteItem`.

  It holds the fields and the writes: the form's params
  (`blank_params/0`, `params_of/1`), the labels rows (`labels_from_params/2`,
  `new_label_from_params/1`, `put_label/2`), `save/6`, which parses the body
  and creates or updates the schema as the user, `delete/3`, and `fields/1`,
  the form's inputs, which each caller wraps in its own `<.form>`. Every id
  in `fields/1` starts with `dom_prefix` (none in the modal; the Workbench
  pane's, `Workbench.dom_prefix/1`, in the editor), so the modal and a tab
  in each pane have ids, and code editors, of their own.

  Every write tells the pages listing the tenant's schemas, whoever makes
  it (`SchemaRegistry.saved/1`), and they read their list again.
  """
  use AlterneraProxyWeb, :html

  require Logger
  require Ash.Query

  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Pipelines.Schema

  @log "[PipelinesLive.SchemaForm]"

  @form_fields ~w(name description body labels)a

  @default_body %{
    "$schema" => "https://json-schema.org/draft/2020-12/schema",
    "type" => "object"
  }

  ## Params

  @doc "A new schema's form: no name, an object schema in 2020-12."
  def blank_params do
    %{"name" => "", "description" => "", "body" => pretty(@default_body)}
  end

  @doc "A saved schema's form, its body pretty-printed."
  def params_of(%Schema{} = schema) do
    %{
      "name" => schema.name,
      "description" => schema.description || "",
      "body" => pretty(schema.body)
    }
  end

  defp pretty(body), do: Jason.encode!(body, pretty: true)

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

  @doc """
  The labels a save stores: the rows as posted, and a pair typed into the
  new row and not yet added, so Enter in that row does not drop it.
  """
  def labels_to_save(form_params, drawn) do
    form_params
    |> labels_from_params(drawn)
    |> put_label(new_label_from_params(form_params))
  end

  ## Writes

  @doc """
  Creates the schema (`editing` nil or `:new`) or updates it from the form's
  `params` and `labels`, as `user` in `tenant_id`. `{:error, field_errors,
  other}` when the body is not a JSON object or the resource refuses: the
  errors for the form's fields, and one sentence for the rest (or nil).
  """
  @spec save(Schema.t() | :new | nil, map(), map(), String.t(), term(), String.t()) ::
          {:ok, Schema.t()} | {:error, keyword(), String.t() | nil}
  def save(editing, params, labels, tenant_id, user, source) do
    case parse_body(params["body"]) do
      {:error, message} ->
        Logger.warning(
          "#{@log} #{source}: schema #{inspect(params["name"])} of tenant #{tenant_id} " <>
            "not saved, its body #{message}"
        )

        {:error, [body: {message, []}], nil}

      {:ok, body} ->
        description = blank_nil(params["description"])

        case write(editing, params, description, body, labels, tenant_id, user) do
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
  end

  defp write(%Schema{} = schema, _params, description, body, labels, tenant_id, user) do
    # The updated_at the form was opened with: a save made elsewhere since
    # refuses this one rather than be written over (`LockedSave`).
    Schema.update(
      schema,
      %{
        description: description,
        body: body,
        labels: labels,
        expected_updated_at: schema.updated_at
      },
      actor: user,
      tenant: tenant_id
    )
  end

  defp write(_new, params, description, body, labels, tenant_id, user) do
    Schema.create(
      %{
        tenant_id: tenant_id,
        name: String.trim(params["name"] || ""),
        description: description,
        body: body,
        labels: labels
      },
      actor: user,
      tenant: tenant_id
    )
  end

  defp name_of(%Schema{name: name}, _params), do: name
  defp name_of(_new, params), do: params["name"]

  # The body's text: JSON, and an object at the top.
  defp parse_body(text) do
    case Jason.decode(text || "") do
      {:ok, body} when is_map(body) ->
        {:ok, body}

      {:ok, _other} ->
        {:error, "must be a JSON object"}

      {:error, %Jason.DecodeError{} = error} ->
        {:error, "is not JSON: " <> Exception.message(error)}
    end
  end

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

  # The name the form is for: the saved one, or the one typed.
  defp form_name(%Schema{name: name}, _form), do: name

  defp form_name(_new, form) do
    case String.trim(form[:name].value || "") do
      "" -> "<name>"
      name -> name
    end
  end

  # The names a body's `$ref` may take: the tenant's schemas and the one
  # being written (a schema may refer to itself).
  defp ref_names(names, editing, form) do
    own =
      case editing do
        %Schema{name: name} -> name
        _new -> String.trim(form[:name].value || "")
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
  attr :names, :list, required: true, doc: "the tenant's schema names, for the body's `$ref`s"
  attr :form_error, :string, default: nil
  attr :dom_prefix, :string, default: ""
  attr :target, :any, required: true

  attr :fill, :boolean,
    default: false,
    doc:
      "the body's code editor takes the height its parent's flex column leaves " <>
        "(`data-fill` on the LuaEditor textarea; the Workbench's editor)"

  @doc """
  The form's inputs: the error callout, the name (on New only) and the
  reference, the description, the labels rows and the body's code editor.
  The labels rows send `add_label` and `remove_label` to `target`.
  """
  def fields(assigns) do
    ~H"""
    <.callout :if={@form_error} id={@dom_prefix <> "pipelines-schema-form-error"} kind={:error}>
      {@form_error}
    </.callout>

    <%= if @editing == :new do %>
      <.input
        field={@form[:name]}
        id={@dom_prefix <> "pipelines-schema-name"}
        type="text"
        label="Name"
        placeholder="orders/Order"
        class="mt-2 block w-full font-mono"
        autocomplete="off"
      />
    <% else %>
      <div>
        <span class="block text-sm font-medium text-gray-700 dark:text-gray-200">
          Name
        </span>
        <p id={@dom_prefix <> "pipelines-schema-form-name"} class="mt-2 font-mono text-sm">
          {@editing.name}
          <span class="ml-2 text-xs font-sans text-gray-500 dark:text-gray-300">
            revision {@editing.revision}
          </span>
        </p>
      </div>
    <% end %>

    <div class="flex items-center gap-2 text-sm">
      <span class="text-gray-500 dark:text-gray-300">Refer to it as</span>
      <code id={@dom_prefix <> "pipelines-schema-ref"} class="font-mono text-xs">
        {ref_text(form_name(@editing, @form))}
      </code>
      <.copy_button
        id={@dom_prefix <> "pipelines-schema-ref-copy"}
        text={ref_text(form_name(@editing, @form))}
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
      <div class="flex items-center justify-between">
        <label
          id={@dom_prefix <> "pipelines-schema-body-label"}
          for={@dom_prefix <> "pipelines-schema-body"}
          class="block text-sm font-medium text-gray-700 dark:text-gray-200"
        >
          JSON Schema
        </label>
        <%!-- Pretty-prints the schema in the editor (the LuaEditor
          hook's "code-editor:format"). --%>
        <button
          type="button"
          id={@dom_prefix <> "pipelines-schema-body-format"}
          phx-click={
            JS.dispatch("code-editor:format", to: "#" <> @dom_prefix <> "pipelines-schema-body")
          }
          title="Format the JSON Schema"
          class="text-xs px-2 py-0.5 text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:bg-blue-50 dark:hover:bg-blue-900/20 rounded transition-colors"
        >
          <.icon name="hero-sparkles" class="w-3 h-3 inline mr-1" /> Format
        </button>
      </div>
      <%!-- The code editor (LuaEditor in its json_schema language,
        CodeMirror) draws into this element and hides the textarea,
        which stays the form's field: keywords, types, formats and
        registry names completed, keyword docs on hover, problems
        marked as they are typed. data-fields is the names a $ref
        may take: the tenant's schemas and this one's own. --%>
      <div
        id={@dom_prefix <> "pipelines-schema-body-cm"}
        class={["mt-2", @fill && "min-h-64 flex-1 basis-0"]}
        phx-update="ignore"
      >
      </div>
      <textarea
        id={@dom_prefix <> "pipelines-schema-body"}
        name={@form[:body].name}
        rows="16"
        spellcheck="false"
        phx-hook="LuaEditor"
        data-language="json_schema"
        data-fields={Jason.encode!(ref_names(@names, @editing, @form))}
        data-editor-parent={@dom_prefix <> "pipelines-schema-body-cm"}
        data-editor-src={~p"/assets/js/lua_editor.js"}
        data-labelled-by={@dom_prefix <> "pipelines-schema-body-label"}
        data-read-only="false"
        data-format-error={@dom_prefix <> "pipelines-schema-body-format-error"}
        data-fill={@fill && "true"}
        class={[
          "alternera-input mt-2 block w-full font-mono text-xs",
          @form[:body].errors != [] && "alternera-input-error"
        ]}
      >{Phoenix.HTML.Form.normalize_value("textarea", @form[:body].value)}</textarea>
      <p
        id={@dom_prefix <> "pipelines-schema-body-format-error"}
        hidden
        class="mt-1 text-xs text-amber-700 dark:text-amber-300"
      >
        Not JSON, so it was left as it is.
      </p>
      <.error :for={message <- field_messages(@form[:body])}>{message}</.error>
    </div>
    """
  end
end
