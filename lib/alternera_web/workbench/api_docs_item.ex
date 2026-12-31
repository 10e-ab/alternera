defmodule AlterneraWeb.Workbench.ApiDocsItem do
  @moduledoc """
  An API definition's docs as a Workbench item
  (`AlterneraWeb.Workbench.Item`), keyed
  `"api-docs:<tenant id>:<definition id>"`: the docs panel
  (`Components.ApiDocsPanel`: version picker, Swagger UI, Try it out for the
  roles that may replay) without the definition's editor, for everyone who
  may read the definition. The Docs page (`PipelinesLive.ApiDocsLive`) is
  the same at an address to share (`path/1`).

  A key may end in `?operation=<METHOD /path>` and `version=<release>`
  (`key/4`): the docs open at that operation of that release, and asked again
  with another, the open tab moves there (`open_key/2`, `reopen/2`). An empty
  `version` is the saved definition; none leaves an open tab at its own. The
  tab keeps the revision it read when
  it opened; the editor's own Docs sub-tab follows saves. The footer's Edit
  opens the definition's editor, for the roles that may write it.
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  alias AlterneraWeb.Components.ApiDocsPanel
  alias AlterneraWeb.PipelinesLive.ApiDefinitionForm
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ApiDefinitionItem

  @doc """
  The Workbench key of a definition's Docs tab, at `operation`
  (`"METHOD /path"`, nil for none) and, with `version:`, at that release
  (nil for the saved definition).
  """
  @spec key(String.t(), String.t(), String.t() | nil, version: String.t() | nil) :: String.t()
  def key(tenant_id, definition_id, operation \\ nil, opts \\ []) do
    query =
      if(operation, do: [operation: operation], else: []) ++
        for {:version, version} <- opts, do: {:version, version || ""}

    "api-docs:#{tenant_id}:#{definition_id}" <>
      if(query == [], do: "", else: "?" <> URI.encode_query(query))
  end

  # ---- Item ----------------------------------------------------------------

  @impl Workbench.Item
  def type, do: "api-docs"

  @impl Workbench.Item
  def valid_id?(id), do: parse_id(id) != :error

  # `<tenant id>:<definition id>`, then `?operation=` and `version=` or
  # nothing: `{tenant_id, definition_id, query}`.
  defp parse_id(id) do
    {base, query} =
      case String.split(id, "?", parts: 2) do
        [base, query] -> {base, query}
        [base] -> {base, ""}
      end

    with [tenant_id, definition_id] <- String.split(base, ":"),
         true <- uuid?(tenant_id) and uuid?(definition_id) do
      {tenant_id, definition_id, URI.decode_query(query)}
    else
      _other -> :error
    end
  end

  defp uuid?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  defp operation(query), do: ApiDocsPanel.operation(query["operation"])

  # The panel takes it only while it is a release.
  defp version(%{"version" => version}) when version != "", do: version
  defp version(_query), do: nil

  @impl Workbench.Item
  def path(id) do
    {tenant_id, definition_id, query} = parse_id(id)
    operation = operation(query)
    {"/pipelines/apis/#{definition_id}/docs", tenant_id: tenant_id, operation: operation}
  end

  @impl Workbench.Item
  def load(id, %{current_user: user}) do
    {tenant_id, definition_id, query} = parse_id(id)

    case ApiDefinitionForm.get(definition_id, tenant_id, user) do
      {:ok, definition} ->
        {:ok,
         %{
           tenant_id: tenant_id,
           definition_id: to_string(definition.id),
           name: definition.name,
           revision: definition.revision,
           operation: operation(query),
           # The version picked in the panel, kept while another tab is
           # selected (`ApiDocsPanel`'s `keep_version`).
           version: version(query),
           can_edit?: PipelineWriteAccess.granted?(PipelineWriteAccess.check(user, tenant_id))
         }}

      {:error, :not_found} ->
        {:error, "API definition #{definition_id} not found in tenant #{tenant_id}"}

      {:error, error} ->
        {:error,
         "API definition #{definition_id} not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  # The tab's key leaves the operation out: one tab per definition.
  @impl Workbench.Item
  def key(%{tenant_id: tenant_id, definition_id: definition_id}),
    do: key(tenant_id, definition_id)

  @impl Workbench.Item
  def open_key(id, tabs) do
    case parse_id(id) do
      {tenant_id, definition_id, _query} ->
        key = key(tenant_id, definition_id)
        if Enum.any?(tabs, &(&1.key == key)), do: key

      :error ->
        nil
    end
  end

  # Asked again at another operation or version: the open tab moves there.
  @impl Workbench.Item
  def reopen(id, %{state: state}) do
    case parse_id(id) do
      {_tenant_id, _definition_id, query} ->
        version = if is_map_key(query, "version"), do: version(query), else: state.version
        %{state | operation: operation(query) || state.operation, version: version}

      :error ->
        state
    end
  end

  @impl Workbench.Item
  def title(%{name: name}), do: "Docs · " <> name

  @impl Workbench.Item
  def handle_info({:api_docs_version, key, version}, %{key: key, state: state}, _ctx),
    do: {:ok, %{state | version: version}, []}

  def handle_info(_message, _tab, _ctx), do: :unhandled

  attr :state, :map, required: true
  attr :target, :string, required: true

  @impl Workbench.Item
  # Called by the Workbench with a plain map, not through HEEx.
  def actions(assigns) do
    ~H"""
    <.item_link
      :if={@state.can_edit?}
      id="workbench-api-docs-edit"
      item={ApiDefinitionItem.key(@state.tenant_id, @state.definition_id)}
      class="alternera-btn alternera-btn-primary w-full sm:w-auto"
    >
      Edit
    </.item_link>
    """
  end

  # ---- Component -----------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab} = assigns

    {:ok,
     socket
     |> assign(:key, tab.key)
     |> assign(:state, tab.state)
     |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))
     |> assign(:current_user, assigns.current_user)}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={Workbench.item_dom_id(@key)} data-workbench-item={@key}>
      <.live_component
        module={ApiDocsPanel}
        id={@dom_prefix <> "api-docs"}
        tenant_id={@state.tenant_id}
        definition_id={@state.definition_id}
        revision={@state.revision}
        operation={@state.operation}
        version={@state.version}
        keep_version={@key}
        current_user={@current_user}
      />
    </div>
    """
  end
end
