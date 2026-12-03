defmodule AlterneraProxyWeb.PipelinesLive.ApiDefinitionForm do
  @moduledoc """
  An API definition's settings form (`AlterneraProxy.Pipelines.ApiDefinition`),
  shared by the APIs tab's New, Import and Generate dialog
  (`PipelinesLive.ApiDefinitionsTab`) and the Settings tab of the
  definition's Workbench editor (`Workbench.ApiDefinitionItem`), as
  `PipelinesLive.SchemaForm` is by `Workbench.SchemaItem`.

  It holds the form's params (`blank_params/0`, `params_of/1`), turning them
  into the resource's attributes (`attrs/2`: the hosts are a reverse site or
  a typed list, never both), the writes (`create/4`, `update/5`, `delete/4`,
  each as the user, each logging its failure), the reads (`get/3`, `sites/2`)
  and `fields/1`, the inputs, which each caller wraps in its own `<.form>`.
  The labels rows post what `SchemaForm`'s do (`label_keys`, `label_values`,
  `new_label`), so `SchemaForm.labels_from_params/2` and its siblings read
  them. Every id in `fields/1` starts with `dom_prefix`.
  """
  use AlterneraProxyWeb, :html

  require Logger
  require Ash.Query

  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.Operations
  alias AlterneraProxyWeb.TenantShow.ReverseSiteForm

  @log "[PipelinesLive.ApiDefinitionForm]"

  # The attributes the form's fields show their errors under.
  @form_fields ~w(name description namespace labels hosts reverse_site_id base_path document source)a

  ## Params

  @doc "A new definition's form: nothing typed, the hosts by reverse site."
  def blank_params do
    %{
      "name" => "",
      "description" => "",
      "namespace" => "",
      "hosts_mode" => "site",
      "reverse_site_id" => "",
      "hosts" => "",
      "base_path" => ""
    }
  end

  @doc "A saved definition's form."
  def params_of(%ApiDefinition{} = definition) do
    %{
      "name" => definition.name,
      "description" => definition.description || "",
      "namespace" => definition.namespace,
      "hosts_mode" => if(definition.reverse_site_id, do: "site", else: "hosts"),
      "reverse_site_id" => definition.reverse_site_id || "",
      "hosts" => Enum.join(definition.hosts || [], "\n"),
      "base_path" => definition.base_path || ""
    }
  end

  @doc """
  The resource's attributes from the form's `params` and `labels`: a site
  (`hosts_mode` `"site"`) clears the typed hosts, and typed hosts (one per
  line, or comma separated) clear the site.
  """
  def attrs(params, labels) do
    {site_id, hosts} =
      case params["hosts_mode"] do
        "hosts" -> {nil, host_list(params["hosts"])}
        _site -> {blank_nil(params["reverse_site_id"]), []}
      end

    %{
      name: String.trim(params["name"] || ""),
      description: blank_nil(params["description"]),
      namespace: String.trim(params["namespace"] || ""),
      labels: labels,
      reverse_site_id: site_id,
      hosts: hosts,
      base_path: blank_nil(params["base_path"])
    }
  end

  @doc """
  The namespace a create dialog suggests for `name`: the name lowercased,
  accents dropped, each run of anything but letters, digits, `_`, `.` and
  `-` one `-`, trimmed of `-`. For an API (`kind` `:api`) a last `api`
  word is dropped ("Orders API" is `orders`); a schema library
  (`:library`) keeps it. `""` when nothing is left.
  """
  @spec suggest_namespace(String.t() | nil, :api | :library) :: String.t()
  def suggest_namespace(name, kind) do
    slug =
      (name || "")
      |> :unicode.characters_to_nfd_binary()
      |> case do
        text when is_binary(text) -> text
        _invalid -> name || ""
      end
      |> String.replace(~r/\p{Mn}/u, "")
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9_.-]+/, "-")
      |> String.replace(~r/-{2,}/, "-")
      |> String.trim("-")

    slug =
      if kind == :api and String.ends_with?(slug, "-api"),
        do: slug |> String.replace_suffix("-api", "") |> String.trim("-"),
        else: slug

    String.slice(slug, 0, 100)
  end

  @doc "Typed hosts: one per line or comma separated, blanks left out."
  def host_list(text) do
    (text || "")
    |> String.split(["\n", ","], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  @doc """
  A document with nothing in it yet, for New: OpenAPI 3.1, `title` as its
  info title, version 1, no paths.
  """
  def blank_document(title) do
    %{
      "openapi" => "3.1.0",
      "info" => %{"title" => title, "version" => "1"},
      "paths" => %{}
    }
  end

  @doc "How many operations (path and method pairs) `document` has."
  def operation_count(document), do: length(Operations.list(document))

  @doc """
  The names under `document`'s own `components.schemas`, sorted: schemas
  written into the document (a definition saved through MCP, the API or
  the editor) rather than moved into the registry by an import.
  """
  def component_schema_names(%{"components" => %{"schemas" => schemas}}) when is_map(schemas),
    do: schemas |> Map.keys() |> Enum.sort()

  def component_schema_names(_document), do: []

  ## Writes

  @doc """
  Creates a definition from `attrs` (with its `document`) as `user`:
  `{:ok, definition}` or `{:error, field_errors, other}` (logged).
  """
  def create(attrs, tenant_id, user, source) do
    attrs
    |> Map.put(:tenant_id, tenant_id)
    |> ApiDefinition.create(actor: user, tenant: tenant_id)
    |> written(attrs[:name], tenant_id, user, source)
  end

  @doc """
  Updates `definition` with `attrs` as `user`, refused when it was saved
  since `definition` was read (`expected_updated_at`): `{:ok, definition}`
  or `{:error, field_errors, other}` (logged).
  """
  def update(%ApiDefinition{} = definition, attrs, tenant_id, user, source) do
    definition
    |> ApiDefinition.update(Map.put(attrs, :expected_updated_at, definition.updated_at),
      actor: user,
      tenant: tenant_id
    )
    |> written(definition.name, tenant_id, user, source)
  end

  defp written({:ok, definition}, _name, tenant_id, user, source) do
    Logger.info(
      "#{@log} #{source}: API definition #{definition.name} of tenant #{tenant_id} saved at " <>
        "revision #{definition.revision} by #{user_id(user)}"
    )

    {:ok, definition}
  end

  defp written({:error, error}, name, tenant_id, user, source) do
    Logger.error(
      "#{@log} #{source}: API definition #{inspect(name)} of tenant #{tenant_id} not saved " <>
        "for #{user_id(user)}: #{inspect(error)}"
    )

    {field_errors, other} = split_errors(error)
    {:error, field_errors, other}
  end

  @doc "Deletes `definition` as `user`: `:ok` or `{:error, message}` (logged)."
  def delete(%ApiDefinition{} = definition, tenant_id, user, source) do
    case destroyed(ApiDefinition.destroy(definition, actor: user, tenant: tenant_id)) do
      :ok ->
        Logger.info(
          "#{@log} #{source}: API definition #{definition.name} of tenant #{tenant_id} " <>
            "deleted by #{user_id(user)}"
        )

        :ok

      {:error, error} ->
        Logger.error(
          "#{@log} #{source}: API definition #{definition.name} of tenant #{tenant_id} not " <>
            "deleted for #{user_id(user)}: #{inspect(error)}"
        )

        {:error, "#{definition.name} was not deleted: " <> ErrorMessage.human(error)}
    end
  end

  defp destroyed(:ok), do: :ok
  defp destroyed({:ok, _record}), do: :ok
  defp destroyed({:error, error}), do: {:error, error}

  @doc """
  Field errors for the form's fields, and one sentence for the rest (a
  denial, a stale save, a failure that names no field).
  """
  def split_errors(%Ash.Error.Invalid{errors: errors}) do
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

  def split_errors(error), do: {[], ErrorMessage.human(error)}

  defp error_field(%{field: field}) when field in @form_fields, do: field
  defp error_field(%{fields: [field | _]}) when field in @form_fields, do: field
  defp error_field(_error), do: nil

  ## Reads

  @doc "`tenant_id`'s definition `id`, read as `user`: `{:error, :not_found}` when there is none."
  @spec get(String.t(), String.t(), term()) :: {:ok, ApiDefinition.t()} | {:error, term()}
  def get(id, tenant_id, user) do
    ApiDefinition
    |> Ash.Query.filter(id == ^id and tenant_id == ^tenant_id)
    |> Ash.read_one(actor: user, tenant: tenant_id)
    |> case do
      {:ok, nil} -> {:error, :not_found}
      other -> other
    end
  end

  @doc """
  The tenant's reverse sites for the site picker, `[%{id, name, hostnames}]`
  by name; none when the read fails (`ReverseSiteForm.load_sites/2` logs it).
  """
  def sites(tenant_id, user) do
    tenant_id
    |> ReverseSiteForm.load_sites(user)
    |> Enum.map(fn site ->
      %{
        id: to_string(site.id),
        name: site.name,
        hostnames: site_hostnames(site)
      }
    end)
    |> Enum.sort_by(& &1.name)
  end

  defp site_hostnames(%{hostnames: hostnames}) when is_list(hostnames),
    do: hostnames |> Enum.map(&hostname/1) |> Enum.sort()

  defp site_hostnames(_site), do: []

  # The site's `hostnames` load as text; a hostname row has its own.
  defp hostname(hostname) when is_binary(hostname), do: hostname
  defp hostname(%{hostname: hostname}), do: hostname

  @doc "What a definition's hosts are, in words: its site's name, or its hosts."
  def hosts_text(%{reverse_site_id: site_id}, sites) when is_binary(site_id) do
    case Enum.find(sites, &(&1.id == to_string(site_id))) do
      nil -> "a reverse site that is gone"
      site -> "site " <> site.name
    end
  end

  def hosts_text(%{hosts: hosts}, _sites), do: Enum.join(hosts || [], ", ")

  @doc """
  Whether a definition only holds schemas: no operation in its document,
  no hosts and no reverse site (a schema library, or the one a namespace's
  first schema made, `ApiDefinitions.ensure_for_namespace/2`). Lists show
  "schemas only" where its hosts would be.
  """
  def schemas_only?(definition), do: ApiDefinitions.library?(definition)

  defp blank_nil(nil), do: nil

  defp blank_nil(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp user_id(%{id: id}), do: id
  defp user_id(_user), do: "nobody"

  ## An import's outcome

  attr :id, :string, required: true

  attr :result, :map,
    required: true,
    doc:
      "`ApiDefinitions.Import.run/4`'s result: `created`, `updated`, `unchanged`, " <>
        "`dropped`, `rewritten`"

  @doc """
  The callout kind an import's outcome shows in: a warning when it left
  something for the user to look at (schemas no longer in the file, parts
  written without their comments), else a success.
  """
  def import_result_kind(result) do
    examples = Map.get(result, :examples, %{})

    if Map.get(result, :dropped, []) == [] and Map.get(result, :rewritten, []) == [] and
         Map.get(examples, :dropped, []) == [] and Map.get(result, :example_notes, []) == [],
       do: :success,
       else: :warning
  end

  @doc """
  What an import did to the registry: the schemas it created, updated and
  left unchanged, the ones under the namespace that the file no longer
  has, and the parts it wrote fresh, without their comments, because they
  could not be cut from the file as written (`rewritten`). The dropped
  schemas are kept (an import never deletes), for the user to delete by
  hand once nothing uses them.
  """
  def import_summary(assigns) do
    ~H"""
    <div id={@id} class="space-y-1 text-sm">
      <p :if={@result.version == :v30} id={@id <> "-converted"}>
        The file was OpenAPI 3.0 and is stored as 3.1.
      </p>
      <p id={@id <> "-counts"}>
        Schemas: {length(@result.created)} created, {length(@result.updated)} updated, {length(
          @result.unchanged
        )} unchanged.
      </p>
      <p :if={@result.created != []} id={@id <> "-created"} class="text-xs">
        Created: <span class="font-mono">{Enum.join(@result.created, ", ")}</span>
      </p>
      <p :if={@result.updated != []} id={@id <> "-updated"} class="text-xs">
        Updated: <span class="font-mono">{Enum.join(@result.updated, ", ")}</span>
      </p>
      <p :if={Map.get(@result, :rewritten, []) != []} id={@id <> "-rewritten"} class="text-xs">
        Written without their comments: <span class="font-mono">{Enum.join(@result.rewritten, ", ")}</span>. They could not be cut from the file as written (an anchor shared with another part, flow style, or a 3.0 schema converted to 3.1), so they were written out fresh.
      </p>
      <p :if={examples_count(@result) > 0} id={@id <> "-examples"}>
        Examples: {length(@result.examples.created)} created, {length(@result.examples.updated)} updated, {length(
          @result.examples.unchanged
        )} unchanged.
      </p>
      <div :if={Map.get(@result, :example_notes, []) != []} id={@id <> "-example-notes"}>
        <p class="font-medium">Examples left out</p>
        <ul class="mt-1 list-disc pl-5 text-xs">
          <li :for={note <- @result.example_notes}>{note}</li>
        </ul>
      </div>
      <div
        :if={get_in(@result, [:examples, :dropped]) not in [nil, []]}
        id={@id <> "-examples-dropped"}
      >
        <p class="font-medium">Examples no longer in the file</p>
        <p class="text-xs">
          The definition has these examples and the file does not. They are kept.
        </p>
        <ul class="mt-1 list-disc pl-5 text-xs font-mono">
          <li :for={label <- @result.examples.dropped}>{label}</li>
        </ul>
      </div>
      <div :if={@result.dropped != []} id={@id <> "-dropped"}>
        <p class="font-medium">No longer in the file</p>
        <p class="text-xs">
          These schemas under the namespace are not in the file any more. They are kept: delete each on the definition's Schemas tab once nothing uses it.
        </p>
        <ul class="mt-1 list-disc pl-5 text-xs font-mono">
          <li :for={name <- @result.dropped}>{name}</li>
        </ul>
      </div>
    </div>
    """
  end

  defp examples_count(%{examples: %{} = examples}),
    do:
      Enum.sum(
        for kind <- [:created, :updated, :unchanged, :dropped],
            do: length(Map.get(examples, kind, []))
      )

  defp examples_count(_result), do: 0

  ## The form's inputs

  attr :form, Phoenix.HTML.Form, required: true
  attr :sites, :list, required: true, doc: "`sites/2`, for the site picker"
  attr :form_error, :string, default: nil
  attr :dom_prefix, :string, default: ""
  attr :target, :any, required: true

  attr :labels, :map,
    default: nil,
    doc: "the labels rows' labels; nil leaves the rows out (the tab's dialog)"

  attr :new_label, :map, default: nil

  attr :library, :boolean,
    default: false,
    doc:
      "a new schema library (the tab's dialog): no hosts, no base path, and the " <>
        "namespace's help says how other definitions refer to its schemas"

  @doc """
  The form's inputs: the error callout, the name, the namespace, the
  description, the labels rows (when `labels` is given), the hosts, a
  segmented "Reverse site / Hosts" control over a site picker or a host
  list, and the base path. The control sends `set_hosts_mode` (`mode`) to `target`, the
  labels rows `add_label` and `remove_label`. For a `library` the hosts and
  the base path are left out: none of their inputs is posted.
  """
  def fields(assigns) do
    assigns =
      assigns
      |> assign(:hosts_mode, assigns.form[:hosts_mode].value || "site")
      |> assign(:library_namespace, library_namespace(assigns.form[:namespace].value))

    ~H"""
    <.callout
      :if={@form_error}
      id={@dom_prefix <> "api-definition-form-error"}
      kind={:error}
      size={:sm}
    >
      {@form_error}
    </.callout>

    <div class="grid grid-cols-1 gap-4 sm:grid-cols-2">
      <.input
        field={@form[:name]}
        id={@dom_prefix <> "api-definition-name"}
        type="text"
        label="Name"
        placeholder={if(@library, do: "Common", else: "Orders API")}
        autocomplete="off"
      />
      <.input
        field={@form[:namespace]}
        id={@dom_prefix <> "api-definition-namespace"}
        type="text"
        label="Namespace"
        placeholder={if(@library, do: "common", else: "orders")}
        class="mt-2 block w-full font-mono"
        autocomplete="off"
      />
    </div>
    <p
      :if={not @library}
      id={@dom_prefix <> "api-definition-namespace-help"}
      class="-mt-2 text-xs text-gray-500 dark:text-gray-300"
    >
      The document's schemas are stored under the namespace: <code class="font-mono">Order</code>
      under <code class="font-mono">orders</code>
      is the schema <code class="font-mono">orders/Order</code>.
    </p>
    <p
      :if={@library}
      id={@dom_prefix <> "api-definition-library-namespace-help"}
      class="-mt-2 text-xs text-gray-500 dark:text-gray-300"
    >
      For schemas several APIs share. A definition or a Validate JSON step refers to one as <code class="font-mono">registry:{@library_namespace}/HealthResponse</code>.
    </p>

    <.input
      field={@form[:description]}
      id={@dom_prefix <> "api-definition-description"}
      type="text"
      label="Description"
    />

    <div :if={not @library} id={@dom_prefix <> "api-definition-hosts-field"}>
      <input type="hidden" name={@form[:hosts_mode].name} value={@hosts_mode} />
      <div class="flex flex-wrap items-center justify-between gap-2 mb-1">
        <span class="block text-sm font-medium text-gray-700 dark:text-gray-300">
          Hosts
        </span>
        <div role="radiogroup" aria-label="Where the hosts come from" class="alternera-segmented">
          <button
            type="button"
            id={@dom_prefix <> "api-definition-hosts-mode-site"}
            role="radio"
            aria-checked={to_string(@hosts_mode == "site")}
            phx-click="set_hosts_mode"
            phx-value-mode="site"
            phx-target={@target}
            class="alternera-segment px-3"
          >
            Reverse site
          </button>
          <button
            type="button"
            id={@dom_prefix <> "api-definition-hosts-mode-hosts"}
            role="radio"
            aria-checked={to_string(@hosts_mode == "hosts")}
            phx-click="set_hosts_mode"
            phx-value-mode="hosts"
            phx-target={@target}
            class="alternera-segment px-3"
          >
            Hosts
          </button>
        </div>
      </div>

      <%= if @hosts_mode == "site" do %>
        <input type="hidden" name={@form[:hosts].name} value={@form[:hosts].value} />
        <.input
          field={@form[:reverse_site_id]}
          id={@dom_prefix <> "api-definition-site"}
          type="select"
          prompt="Pick a reverse site"
          options={Enum.map(@sites, &{&1.name, &1.id})}
        />
        <p
          :if={site = Enum.find(@sites, &(&1.id == @form[:reverse_site_id].value))}
          id={@dom_prefix <> "api-definition-site-hostnames"}
          class="mt-1 text-xs text-gray-500 dark:text-gray-300"
        >
          Follows the site's hostnames:
          <span class="font-mono">{Enum.join(site.hostnames, ", ")}</span>
        </p>
        <p
          :if={@sites == []}
          id={@dom_prefix <> "api-definition-no-sites"}
          class="mt-1 text-xs text-gray-500 dark:text-gray-300"
        >
          This tenant has no reverse sites; list the hosts instead.
        </p>
      <% else %>
        <input
          type="hidden"
          name={@form[:reverse_site_id].name}
          value={@form[:reverse_site_id].value}
        />
        <.input
          field={@form[:hosts]}
          id={@dom_prefix <> "api-definition-hosts"}
          type="textarea"
          rows="3"
          placeholder={hosts_placeholder()}
          class="mt-2 block w-full font-mono"
        />
        <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
          One host per line: an exact host, or <code class="font-mono">*.suffix</code>
          for every name below the suffix.
        </p>
      <% end %>
      <.error :for={message <- extra_messages(@form, @hosts_mode)}>{message}</.error>
    </div>

    <div :if={not @library} id={@dom_prefix <> "api-definition-base-path-field"}>
      <.input
        field={@form[:base_path]}
        id={@dom_prefix <> "api-definition-base-path"}
        type="text"
        label="Base path"
        placeholder="/v1"
        class="mt-2 block w-full font-mono"
        autocomplete="off"
      />
      <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
        The path the document's paths come after, as OpenAPI's <code class="font-mono">servers</code>
        url: under <code class="font-mono">/v1</code>
        the document's <code class="font-mono">/orders</code>
        is a request to <code class="font-mono">/v1/orders</code>. Only pipelines under it belong
        to the API. Leave it empty when the paths are written in full.
      </p>
    </div>

    <div
      :if={@labels}
      id={@dom_prefix <> "api-definition-labels"}
      class="border-t border-gray-200 dark:border-gray-700 pt-4"
    >
      <div class="flex items-center justify-between mb-3">
        <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300">
          Labels
        </h3>
        <span class="text-xs text-gray-500 dark:text-gray-300">
          Key-value pairs to organize definitions
        </span>
      </div>

      <div class="space-y-2">
        <div
          :for={{{key, value}, index} <- Enum.with_index(Enum.sort(@labels))}
          id={@dom_prefix <> "api-definition-label-#{index}"}
          class="alternera-field-group relative flex items-center gap-2"
        >
          <input type="hidden" name={"label_keys[#{index}]"} value={key} />
          <label
            for={@dom_prefix <> "api-definition-label-value-#{index}"}
            class="text-sm font-medium text-gray-700 dark:text-gray-300 min-w-0 flex-shrink-0"
          >
            {key}:
          </label>
          <input
            type="text"
            id={@dom_prefix <> "api-definition-label-value-#{index}"}
            name={"label_values[#{index}]"}
            value={value}
            phx-debounce="300"
            class="alternera-input-sm flex-1"
          />
          <button
            type="button"
            id={@dom_prefix <> "api-definition-label-remove-#{index}"}
            phx-click="remove_label"
            phx-value-key={key}
            phx-target={@target}
            class="alternera-icon-btn flex-shrink-0"
            aria-label={"Remove label #{key}"}
          >
            <.icon name="hero-trash" class="h-3 w-3" />
          </button>
        </div>

        <div class="flex items-center gap-2">
          <input
            type="text"
            id={@dom_prefix <> "api-definition-new-label-key"}
            name="new_label[key]"
            value={@new_label["key"]}
            placeholder="Key (e.g., team)"
            aria-label="New label's key"
            autocomplete="off"
            class="alternera-input-sm flex-1 min-w-0"
          />
          <input
            type="text"
            id={@dom_prefix <> "api-definition-new-label-value"}
            name="new_label[value]"
            value={@new_label["value"]}
            placeholder="Value (e.g., orders)"
            aria-label="New label's value"
            autocomplete="off"
            class="alternera-input-sm flex-1 min-w-0"
          />
          <button
            type="button"
            id={@dom_prefix <> "api-definition-add-label"}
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
    """
  end

  # The namespace a library's help shows in its example reference: the one
  # typed, `common` while it is blank.
  defp library_namespace(namespace) do
    case String.trim(namespace || "") do
      "" -> "common"
      namespace -> namespace
    end
  end

  # The hosts' errors when the site picker is shown (the resource puts
  # "name a reverse site or list hosts" on `hosts`), and the site's when
  # the list is: each shown under the control the user sees.
  defp extra_messages(form, "site"), do: messages(form, :hosts)
  defp extra_messages(form, _hosts), do: messages(form, :reverse_site_id)

  defp messages(form, field) do
    for {message, _opts} <- Keyword.get_values(form.errors, field), do: message
  end

  # One example host per line. A function, not a string literal in braces
  # in the template: the HEEx formatter turns that into a plain attribute,
  # where the escaped newline is two characters, not a line break.
  defp hosts_placeholder, do: "shop.example.com\n*.api.example.com"
end
