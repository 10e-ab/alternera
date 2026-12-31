defmodule AlterneraWeb.Workbench.SchemaHistoryItem do
  @moduledoc """
  A stored JSON Schema's version history as a Workbench item
  (`AlterneraWeb.Workbench.Item`), keyed
  `"schema-history:<tenant id>:<schema id>"`: the version history panel
  (`Components.VersionHistory`) for a schema. Every save of a schema is a
  version (`Schema.Version`, a snapshot with who made it), so the panel
  lists them, shows what each changed since the one before, compares two
  and restores one.

  The tenant is in the key, as in `Workbench.SchemaItem`, and the tab opens
  with `tenant: :key`. Behind the `version_history` feature, as the
  pipeline's History is. A restore is an ordinary schema update by the user
  (`Schema`'s `:update`, through the locked save): the body, description
  and labels come back, the name and format stay, and a restore that
  changes the body takes the next revision. It reaches live traffic under
  release control only with a release, as any schema edit does. Restoring
  needs pipeline write access (`PipelineWriteAccess`), as editing a schema
  does; everyone who may read the schema may read its history.

  The footer's Edit opens the schema's editor tab, or selects it. An editor
  tab already open keeps what it read until Discard reads the schema again.
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger

  alias AlterneraWeb.PipelinesLive.SchemaForm
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.SchemaItem

  @doc "The Workbench key of a schema's history tab."
  @spec key(String.t(), String.t()) :: String.t()
  def key(tenant_id, schema_id), do: "schema-history:#{tenant_id}:#{schema_id}"

  # ---- Item ----------------------------------------------------------------

  @impl Workbench.Item
  def type, do: "schema-history"

  @impl Workbench.Item
  def valid_id?(id), do: parse_id(id) != :error

  defp parse_id(id) do
    with [tenant_id, schema_id] <- String.split(id, ":"),
         true <- uuid?(tenant_id) and uuid?(schema_id) do
      {tenant_id, schema_id}
    else
      _other -> :error
    end
  end

  defp uuid?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl Workbench.Item
  def path(id) do
    {tenant_id, schema_id} = parse_id(id)
    {"/pipelines/schemas/#{schema_id}/history", tenant_id: tenant_id}
  end

  @impl Workbench.Item
  def load(id, %{current_user: user}) do
    {tenant_id, schema_id} = parse_id(id)

    with true <-
           Alternera.Licensing.feature_enabled?(:version_history) || {:error, :unlicensed},
         {:ok, schema} <- SchemaForm.get(schema_id, tenant_id, user) do
      access = PipelineWriteAccess.check(user, tenant_id)

      {:ok,
       %{
         tenant_id: tenant_id,
         schema_id: to_string(schema.id),
         name: schema.name,
         write_access: access,
         can_restore?: PipelineWriteAccess.granted?(access)
       }}
    else
      {:error, :unlicensed} ->
        {:error, "the version_history feature is not licensed"}

      {:error, :not_found} ->
        {:error, "schema #{schema_id} not found in tenant #{tenant_id}"}

      {:error, error} ->
        {:error, "schema #{schema_id} not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  @doc """
  The state `load/2` gives, for the schema editor's History sub-tab
  (`Workbench.SchemaItem`, which draws this component `embedded` and takes
  its restore messages): from the schema and the editor's write access.
  """
  @spec embedded_state(String.t(), map(), term()) :: map()
  def embedded_state(tenant_id, schema, write_access),
    do: %{
      tenant_id: tenant_id,
      schema_id: to_string(schema.id),
      name: schema.name,
      write_access: write_access,
      can_restore?: PipelineWriteAccess.granted?(write_access)
    }

  @impl Workbench.Item
  def key(%{tenant_id: tenant_id, schema_id: schema_id}), do: key(tenant_id, schema_id)

  @impl Workbench.Item
  def title(%{name: name}), do: "History · " <> name

  @impl Workbench.Item
  def handle_info({:version_restored, id}, %{state: %{schema_id: id} = state}, _ctx),
    do: {:ok, state, [{:notify, :success, "Schema #{state.name} restored"}]}

  def handle_info({:version_restore_failed, id}, %{state: %{schema_id: id} = state}, _ctx),
    do: {:ok, state, [{:notify, :error, "Failed to restore the schema #{state.name}"}]}

  def handle_info({:version_restore_refused, id}, %{state: %{schema_id: id} = state}, _ctx),
    do:
      {:ok, state,
       [{:notify, :error, PipelineWriteAccess.refusal_message(state.write_access, "restore")}]}

  def handle_info(_message, _tab, _ctx), do: :unhandled

  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :any, required: true, doc: "the pane it is in (`Workbench.pane_id/2`)"

  @impl Workbench.Item
  # Called by the Workbench with a plain map, not through HEEx, so it
  # cannot `assign/3`.
  def actions(assigns) do
    ~H"""
    <.item_link
      :if={@state.can_restore?}
      id={Workbench.pane_id("workbench-schema-history-edit", @pane)}
      item={SchemaItem.key(@state.tenant_id, @state.schema_id)}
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
     |> assign(:pane, assigns[:pane] || 0)
     |> assign(:embedded, Map.get(assigns, :embedded, false))
     |> assign(:current_user, assigns.current_user)}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <%!-- Embedded in the schema editor, it is not a Workbench tab. --%>
    <div
      id={if(@embedded, do: @key <> "-embedded", else: Workbench.item_dom_id(@key, @pane))}
      data-workbench-item={if(@embedded, do: nil, else: @key)}
    >
      <.live_component
        module={AlterneraWeb.Components.VersionHistory}
        id={
          if(@pane == :page, do: "page-", else: "") <>
            "wb-schema-history-#{@state.schema_id}" <> if(@embedded, do: "-embedded", else: "")
        }
        version_module={Alternera.Pipelines.Schema.Version}
        resource_id={@state.schema_id}
        tenant_id={@state.tenant_id}
        resource_label="Schema"
        current_user={@current_user}
        can_restore={@state.can_restore?}
      />
    </div>
    """
  end

  @impl Phoenix.LiveComponent
  def handle_event(event, params, socket) do
    Logger.warning(
      "[Workbench.SchemaHistoryItem] Ignoring #{inspect(event)} (#{inspect(params)}): " <>
        "the history tab offers no events of its own"
    )

    {:noreply, socket}
  end
end
