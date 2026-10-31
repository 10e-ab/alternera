defmodule AlterneraProxyWeb.Workbench.PipelineHistoryItem do
  @moduledoc """
  A pipeline's version history as a Workbench item
  (`AlterneraProxyWeb.Workbench.Item`), keyed
  `"pipeline-history:<pipeline id>"`: the panel the editor's History
  button shows below the editor with the Workbench off
  (`Components.VersionHistory`), in a tab of its own after the editor.

  Behind the `version_history` feature, as the button is: without it the
  tab opens nothing. The state is what the panel needs, read when the tab
  opens as the user in the tab's tenant: the pipeline's id and name and
  whether the user may restore (`PipelineWriteAccess`). The versions are
  the panel's own read, again each time the tab is drawn.

  A restore writes the pipeline as any save does: an editor open on it
  sees the change through its editing session. The panel reports the
  restore to its process, the Workbench's, which offers the message to the
  selected tab first: this one answers it with the toast the editor's
  panel shows (`handle_info/3`). The footer's Edit (or Open in editor)
  opens the pipeline's editor as a tab, or selects it.
  """

  use AlterneraProxyWeb, :live_component

  @behaviour AlterneraProxyWeb.Workbench.Item

  require Logger

  import AlterneraProxyWeb.PipelinesLive.FlowComponents, only: [edit_link: 1]

  alias AlterneraProxyWeb.Live.Shared.PipelineEditorHost
  alias AlterneraProxyWeb.PipelineWriteAccess
  alias AlterneraProxyWeb.Workbench

  @doc "The Workbench key of a pipeline's history tab."
  @spec workbench_key(String.t()) :: String.t()
  def workbench_key(pipeline_id), do: "pipeline-history:#{pipeline_id}"

  # ---- Item ----------------------------------------------------------------

  @impl AlterneraProxyWeb.Workbench.Item
  def type, do: "pipeline-history"

  @impl AlterneraProxyWeb.Workbench.Item
  def valid_id?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl AlterneraProxyWeb.Workbench.Item
  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    with true <-
           AlterneraProxy.Licensing.feature_enabled?(:version_history) || {:error, :unlicensed},
         {:ok, pipeline} <- PipelineEditorHost.load_pipeline(id, user, tenant_id) do
      access = PipelineWriteAccess.check(user, tenant_id)

      {:ok,
       %{
         pipeline_id: to_string(pipeline.id),
         name: pipeline.name,
         write_access: access,
         can_restore?: PipelineWriteAccess.granted?(access)
       }}
    else
      {:error, :unlicensed} -> {:error, "the version_history feature is not licensed"}
      {:error, error} -> {:error, "not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  @impl AlterneraProxyWeb.Workbench.Item
  def title(%{name: name}), do: "History · " <> name

  @impl AlterneraProxyWeb.Workbench.Item
  def handle_info({:version_restored, id}, %{state: %{pipeline_id: id} = state}, _ctx),
    do: {:ok, state, [{:notify, :success, "Version restored successfully"}]}

  def handle_info({:version_restore_failed, id}, %{state: %{pipeline_id: id} = state}, _ctx),
    do: {:ok, state, [{:notify, :error, "Failed to restore version"}]}

  def handle_info({:version_restore_refused, id}, %{state: %{pipeline_id: id} = state}, _ctx) do
    message = PipelineEditorHost.version_restore_refused_message(state.write_access)
    {:ok, state, [{:notify, :error, message}]}
  end

  def handle_info(_message, _tab, _ctx), do: :unhandled

  attr :state, :map, required: true
  attr :target, :string, required: true

  @impl AlterneraProxyWeb.Workbench.Item
  # Called by the Workbench with a plain map, not through HEEx, so it
  # cannot `assign/3`.
  def actions(assigns) do
    ~H"""
    <.edit_link
      id="workbench-pipeline-history-edit"
      pipeline_id={@state.pipeline_id}
      can_write?={@state.can_restore?}
      class="alternera-btn alternera-btn-primary w-full sm:w-auto"
    />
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
     |> assign(:tenant_id, tab.tenant_id)
     |> assign(:current_user, assigns.current_user)}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={Workbench.item_dom_id(@key)} data-workbench-item={@key}>
      <.live_component
        module={AlterneraProxyWeb.Components.VersionHistory}
        id={"wb-pipeline-history-#{@state.pipeline_id}"}
        version_module={AlterneraProxy.Pipelines.Pipeline.Version}
        resource_id={@state.pipeline_id}
        tenant_id={@tenant_id}
        resource_label="Pipeline"
        current_user={@current_user}
        can_restore={@state.can_restore?}
      />
    </div>
    """
  end

  @impl Phoenix.LiveComponent
  def handle_event(event, params, socket) do
    Logger.warning(
      "[Workbench.PipelineHistoryItem] Ignoring #{inspect(event)} (#{inspect(params)}): " <>
        "the history tab offers no events of its own"
    )

    {:noreply, socket}
  end
end
