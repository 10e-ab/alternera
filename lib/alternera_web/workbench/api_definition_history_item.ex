defmodule AlterneraWeb.Workbench.ApiDefinitionHistoryItem do
  @moduledoc """
  An API definition's version history as a Workbench item
  (`AlterneraWeb.Workbench.Item`), keyed
  `"api-definition-history:<tenant id>:<definition id>"`: the schema
  history tab's panel (`Workbench.SchemaHistoryItem`,
  `Components.VersionHistory`) for a definition. Every save of a definition
  is a version (`ApiDefinition.Version`, a snapshot with who made it), so
  the panel lists them, shows what each changed since the one before,
  compares two and restores one.

  The tenant is in the key, and the tab opens with `tenant: :key`. Behind
  the `version_history` feature, as the schema's History is.

  Restoring a version restores the document (its text) only (a decision): the
  definition's name, description, labels, namespace and hosts stay as they
  are, and the revision is the restore's own (`VersionHistory` skips every
  other field for an `ApiDefinition`). The document refers to registry
  schemas by name, and a version records the revision of each it reached
  (`schema_revisions`). So before the Restore button, an opened version
  lists the schemas whose body today differs from the one at the recorded
  revision, or that are gone, each with a Restore of its own: the
  schema's text at that revision saved again (a new revision of the
  schema, as a schema's own History restores), or the schema created
  again with it. The list is read again after each of those restores.

  Restoring needs pipeline write access (`PipelineWriteAccess`), as editing
  a definition does; everyone who may read the definition may read its
  history. The footer's Edit opens the definition's editor tab, or selects
  it.

  The definition's editor (`Workbench.ApiDefinitionItem`) draws the same
  component as its History sub-tab (`embedded`, with `embedded_state/3`):
  it then claims no Workbench tab of its own, and the editor takes its
  restore messages.
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger

  alias Alternera.Pipelines.Schema
  alias Alternera.Pipelines.SchemaRegistry
  alias AlterneraWeb.PipelinesLive.ApiDefinitionForm
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ApiDefinitionItem

  @log "[Workbench.ApiDefinitionHistoryItem]"

  @doc "The Workbench key of a definition's history tab."
  @spec key(String.t(), String.t()) :: String.t()
  def key(tenant_id, definition_id), do: "api-definition-history:#{tenant_id}:#{definition_id}"

  # ---- Item ----------------------------------------------------------------

  @impl Workbench.Item
  def type, do: "api-definition-history"

  @impl Workbench.Item
  def valid_id?(id), do: parse_id(id) != :error

  defp parse_id(id) do
    with [tenant_id, definition_id] <- String.split(id, ":"),
         true <- uuid?(tenant_id) and uuid?(definition_id) do
      {tenant_id, definition_id}
    else
      _other -> :error
    end
  end

  defp uuid?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl Workbench.Item
  def path(id) do
    {tenant_id, definition_id} = parse_id(id)
    {"/pipelines/apis/#{definition_id}/history", tenant_id: tenant_id}
  end

  @impl Workbench.Item
  def load(id, %{current_user: user}) do
    {tenant_id, definition_id} = parse_id(id)

    with true <-
           Alternera.Licensing.feature_enabled?(:version_history) || {:error, :unlicensed},
         {:ok, definition} <- ApiDefinitionForm.get(definition_id, tenant_id, user) do
      access = PipelineWriteAccess.check(user, tenant_id)

      {:ok,
       %{
         tenant_id: tenant_id,
         definition_id: to_string(definition.id),
         name: definition.name,
         write_access: access,
         can_restore?: PipelineWriteAccess.granted?(access)
       }}
    else
      {:error, :unlicensed} ->
        {:error, "the version_history feature is not licensed"}

      {:error, :not_found} ->
        {:error, "API definition #{definition_id} not found in tenant #{tenant_id}"}

      {:error, error} ->
        {:error,
         "API definition #{definition_id} not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  @doc """
  The state `load/2` gives, for the editor's History sub-tab: from the
  definition and the write access the editor already holds.
  """
  @spec embedded_state(String.t(), map(), term()) :: map()
  def embedded_state(tenant_id, definition, write_access),
    do: %{
      tenant_id: tenant_id,
      definition_id: to_string(definition.id),
      name: definition.name,
      write_access: write_access,
      can_restore?: PipelineWriteAccess.granted?(write_access)
    }

  @impl Workbench.Item
  def key(%{tenant_id: tenant_id, definition_id: definition_id}),
    do: key(tenant_id, definition_id)

  @impl Workbench.Item
  def title(%{name: name}), do: "History · " <> name

  @impl Workbench.Item
  def handle_info({:version_restored, id}, %{state: %{definition_id: id} = state}, _ctx),
    do:
      {:ok, state, [{:notify, :success, "The document of API definition #{state.name} restored"}]}

  def handle_info({:version_restore_failed, id}, %{state: %{definition_id: id} = state}, _ctx),
    do: {:ok, state, [{:notify, :error, "Failed to restore the API definition #{state.name}"}]}

  def handle_info({:version_restore_refused, id}, %{state: %{definition_id: id} = state}, _ctx),
    do:
      {:ok, state,
       [{:notify, :error, PipelineWriteAccess.refusal_message(state.write_access, "restore")}]}

  # A schema restored from this tab's list (the component's own toast).
  def handle_info({:api_definition_history_notify, key, kind, message}, %{key: key} = tab, _ctx),
    do: {:ok, tab.state, [{:notify, kind, message}]}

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
      id={Workbench.pane_id("workbench-api-definition-history-edit", @pane)}
      item={ApiDefinitionItem.key(@state.tenant_id, @state.definition_id)}
      class="alternera-btn alternera-btn-primary w-full sm:w-auto"
    >
      Edit
    </.item_link>
    """
  end

  # ---- Component -----------------------------------------------------------

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, :refresh, 0)}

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
    <%!-- Embedded in the editor, it is not a Workbench tab: no
         data-workbench-item, which the assistant's place reads. --%>
    <div
      id={if(@embedded, do: @key <> "-embedded", else: Workbench.item_dom_id(@key, @pane))}
      data-workbench-item={if(@embedded, do: nil, else: @key)}
    >
      <.live_component
        module={AlterneraWeb.Components.VersionHistory}
        id={
          if(@pane == :page, do: "page-", else: "") <>
            "wb-api-definition-history-#{@state.definition_id}" <> if(@embedded, do: "-embedded", else: "")
        }
        version_module={Alternera.Pipelines.ApiDefinition.Version}
        resource_id={@state.definition_id}
        tenant_id={@state.tenant_id}
        resource_label="API definition"
        current_user={@current_user}
        can_restore={@state.can_restore?}
        restore_details={restore_details(@state, @myself, @refresh)}
      />
    </div>
    """
  end

  # What an opened version shows above its Restore: the schemas that differ
  # from it. `refresh` changes after a schema restore, so the version
  # history draws the list again.
  defp restore_details(state, myself, refresh) do
    fn version ->
      schema_differences(%{
        version: version,
        differences: differences(state.tenant_id, version),
        can_restore?: state.can_restore?,
        myself: myself,
        refresh: refresh
      })
    end
  end

  @impl Phoenix.LiveComponent
  def handle_event("restore_schema", %{"name" => name, "revision" => revision}, socket) do
    %{state: state, current_user: user} = socket.assigns
    access = PipelineWriteAccess.check(user, state.tenant_id)

    with :granted <- access,
         {revision, ""} <- Integer.parse(revision),
         {:ok, source} <- revision_source(state.tenant_id, name, revision) do
      case restore_schema(state.tenant_id, name, source, user) do
        {:ok, schema} ->
          Logger.info(
            "#{@log} schema #{name} of tenant #{state.tenant_id} restored to revision " <>
              "#{revision} (now #{schema.revision}) by #{user_id(user)}"
          )

          notify(socket, :success, "Schema #{name} restored to revision #{revision}")
          {:noreply, assign(socket, :refresh, socket.assigns.refresh + 1)}

        {:error, error} ->
          Logger.error(
            "#{@log} schema #{name} of tenant #{state.tenant_id} not restored to revision " <>
              "#{revision} for #{user_id(user)}: #{inspect(error)}"
          )

          notify(socket, :error, "Schema #{name} was not restored")
          {:noreply, socket}
      end
    else
      access when access in [:denied, :unknown] ->
        PipelineWriteAccess.log_refusal(
          "ApiDefinitionHistoryItem restore_schema",
          user,
          state.tenant_id,
          access
        )

        notify(socket, :error, PipelineWriteAccess.refusal_message(access, "restore"))
        {:noreply, socket}

      _bad_revision_or_missing ->
        Logger.warning(
          "#{@log} schema #{inspect(name)} revision #{inspect(revision)} of tenant " <>
            "#{state.tenant_id} cannot be restored: no such revision"
        )

        notify(socket, :error, "Revision #{revision} of schema #{name} could not be read")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning(
      "#{@log} Ignoring #{inspect(event)} (#{inspect(params)}): the history tab does not offer it"
    )

    {:noreply, socket}
  end

  defp notify(socket, kind, message),
    do: send(self(), {:api_definition_history_notify, socket.assigns.key, kind, message})

  defp revision_source(tenant_id, name, revision) do
    case SchemaRegistry.revision_source(tenant_id, name, revision) do
      {:ok, source} -> {:ok, source}
      :error -> :missing
    end
  end

  # The schema's text at the revision saved again, or the schema created
  # again with it when it is gone.
  defp restore_schema(tenant_id, name, source, user) do
    opts = [actor: user, tenant: tenant_id]

    case Schema.get_by_name(tenant_id, name, opts) do
      {:ok, %Schema{} = schema} -> Schema.update(schema, %{source: source}, opts)
      {:ok, nil} -> Schema.create(%{tenant_id: tenant_id, name: name, source: source}, opts)
      {:error, error} -> {:error, error}
    end
  end

  # The schemas a version reached (`schema_revisions`) that differ today:
  # `{:ok, [%{name, revision, current, status: :changed | :deleted}]}`, or
  # `:error` when the registry cannot be read (logged). A schema saved
  # since, with the body of the recorded revision again (a restore), does
  # not differ.
  defp differences(tenant_id, version) do
    recorded = (version.changes || %{})["schema_revisions"] || %{}

    if recorded == %{} do
      {:ok, []}
    else
      case SchemaRegistry.current_revisions(tenant_id) do
        {:ok, current} ->
          {:ok,
           recorded
           |> Enum.sort()
           |> Enum.flat_map(&difference(tenant_id, &1, current))}

        {:error, error} ->
          Logger.error(
            "#{@log} the schemas of tenant #{tenant_id} not read to compare with a version: " <>
              inspect(error)
          )

          :error
      end
    end
  end

  defp difference(tenant_id, {name, revision}, current) do
    case Map.fetch(current, name) do
      :error ->
        [%{name: name, revision: revision, current: nil, status: :deleted}]

      {:ok, ^revision} ->
        []

      {:ok, now} ->
        if same_body?(tenant_id, name, revision),
          do: [],
          else: [%{name: name, revision: revision, current: now, status: :changed}]
    end
  end

  defp same_body?(tenant_id, name, revision) do
    with {:ok, then} <- SchemaRegistry.revision_body(tenant_id, name, revision),
         {:ok, now} <- SchemaRegistry.newest_body(tenant_id, name) do
      then == now
    else
      _unreadable -> false
    end
  end

  defp user_id(%{id: id}), do: id
  defp user_id(_user), do: "nobody"

  @doc false
  # A schema name in a DOM id: `orders/Order` as `orders-Order`.
  def dom_name(name), do: String.replace(name, ~r/[^A-Za-z0-9_-]/, "-")

  # ---- The schemas that differ ----------------------------------------------

  attr :version, :map, required: true
  attr :differences, :any, required: true
  attr :can_restore?, :boolean, required: true
  attr :myself, :any, required: true
  attr :refresh, :integer, required: true

  defp schema_differences(assigns) do
    ~H"""
    <div
      id={"api-definition-version-#{@version.id}-schemas"}
      data-refresh={@refresh}
      class="space-y-1 text-xs"
    >
      <p class="text-gray-600 dark:text-gray-300">
        Restore brings back this version's document only.
      </p>
      <%= case @differences do %>
        <% :error -> %>
          <p class="text-gray-500 dark:text-gray-300">
            The schemas could not be compared with this version.
          </p>
        <% {:ok, []} -> %>
          <p
            id={"api-definition-version-#{@version.id}-schemas-same"}
            class="text-gray-500 dark:text-gray-300"
          >
            Every schema it refers to is as it was then.
          </p>
        <% {:ok, differences} -> %>
          <p class="font-medium text-gray-700 dark:text-gray-200">
            Schemas that differ from this version
          </p>
          <ul class="space-y-1">
            <li
              :for={difference <- differences}
              id={"api-definition-version-#{@version.id}-schema-#{dom_name(difference.name)}"}
              class="flex flex-wrap items-center gap-2"
            >
              <span class="font-mono">{difference.name}</span>
              <span class="text-gray-500 dark:text-gray-300">
                <%= if difference.status == :deleted do %>
                  revision {difference.revision} then, deleted since
                <% else %>
                  revision {difference.revision} then, {difference.current} now
                <% end %>
              </span>
              <button
                :if={@can_restore?}
                type="button"
                phx-click="restore_schema"
                phx-value-name={difference.name}
                phx-value-revision={difference.revision}
                phx-target={@myself}
                data-confirm={"Restore the schema #{difference.name} to its body at revision #{difference.revision}? It is saved as a new revision."}
                class="alternera-btn alternera-btn-secondary alternera-btn-xs"
              >
                Restore
              </button>
            </li>
          </ul>
      <% end %>
    </div>
    """
  end
end
