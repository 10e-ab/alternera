defmodule ReactiveProxyWeb.PipelinesLive.Flow do
  @moduledoc """
  The flow view of one pipeline as a page, `/pipelines/:id/flow`: its steps
  drawn as a read-only diagram (`PipelinesLive.FlowState`, drawn by
  `PipelinesLive.FlowComponents`), Before, Implementation and After in
  flow order and On error apart, each container (choice, try, cache) a box
  with a lane per branch, and on request the pipelines that wrap it.

  The app's Flow links open the same view as a Workbench tab
  (`Workbench.PipelineFlowItem`); this page is the address to share, and
  what those links reach with the Workbench off.

  Reading is open to every member of the pipeline's tenant, as in the
  editor; the page offers no write. A save of the pipeline or of one of
  its wrappers redraws it (the tenant's `pipelines:<id>` topic).
  """

  use ReactiveProxyWeb, :live_view

  import ReactiveProxyWeb.Components.HelpLink, only: [help_link: 1]
  import ReactiveProxyWeb.PipelinesLive.FlowComponents, only: [flow_view: 1, edit_link: 1]

  require Logger

  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxyWeb.PipelinesLive.FlowState

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    user = socket.assigns.current_user

    case load(id, user) do
      {:ok, pipeline} ->
        if connected?(socket),
          do: Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "pipelines:#{pipeline.tenant_id}")

        {:ok,
         socket
         |> assign(:current_scope, user)
         |> assign(:current_uri, "/pipelines/#{pipeline.id}/flow")
         |> assign(:page_title, "Flow: #{pipeline.name}")
         |> assign(:flow, FlowState.build(pipeline, user))}

      {:error, message} ->
        {:ok,
         socket
         |> put_flash(:error, message)
         |> push_navigate(to: ~p"/pipelines")}
    end
  end

  defp load(id, user) do
    case Pipeline.get_pipeline(id, actor: user) do
      {:ok, pipeline} ->
        {:ok, pipeline}

      {:error, error} ->
        if not_found?(Ash.Error.to_error_class(error)) do
          Logger.warning("Pipeline flow: pipeline #{id} not found for #{user && user.id}")
          {:error, "Pipeline not found"}
        else
          Logger.error("Pipeline flow: failed to load pipeline #{id}: #{inspect(error)}")
          {:error, "Could not load that pipeline"}
        end
    end
  end

  defp not_found?(%{errors: errors}),
    do: Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1))

  defp not_found?(_error), do: false

  @impl true
  def handle_event("select_node", %{"path" => path}, socket) do
    {:noreply, update(socket, :flow, &FlowState.select(&1, path))}
  end

  def handle_event("close_node", _params, socket) do
    {:noreply,
     socket
     |> update(:flow, &FlowState.deselect/1)
     |> push_event("flow-deselect", %{})}
  end

  def handle_event("toggle_wrappers", _params, socket) do
    {:noreply,
     socket
     |> update(:flow, &FlowState.toggle_wrappers/1)
     |> push_event("flow-refit", %{})}
  end

  @impl true
  def handle_info({:pipeline_changed, _tenant_id, id, _meta}, socket) do
    if to_string(id) in FlowState.pipeline_ids(socket.assigns.flow) do
      {:noreply, update(socket, :flow, &FlowState.refresh(&1, socket.assigns.current_user))}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:pipelines_deleted, _tenant_id, ids, _meta}, socket) do
    ids = Enum.map(ids, &to_string/1)

    if to_string(socket.assigns.flow.pipeline.id) in ids do
      {:noreply, update(socket, :flow, &%{&1 | deleted?: true})}
    else
      {:noreply, socket}
    end
  end

  # The tenant's topic carries compilation results too; this page has no
  # use for them.
  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_user={@current_user}
      user_tenants={@user_tenants}
      default_tenant_id={@default_tenant_id}
      static_changed?={@static_changed?}
      current_uri={@current_uri}
      active_section={:pipelines}
      persistent_notifications={@persistent_notifications}
    >
      <div class="mb-4 flex flex-wrap items-center gap-3">
        <div class="min-w-0 flex-1">
          <nav class="mb-1 text-sm" aria-label="Breadcrumb">
            <.link
              navigate={~p"/pipelines"}
              class="text-blue-600 hover:underline dark:text-blue-400"
            >
              Pipelines
            </.link>
            <span class="mx-1 text-gray-400">/</span>
            <span class="text-gray-600 dark:text-gray-300">Flow</span>
          </nav>
          <h1 class="truncate text-xl font-bold text-gray-900 dark:text-white">
            {@flow.pipeline.name} <.help_link topic={:pipeline_flow} />
          </h1>
        </div>
        <span :if={not @flow.pipeline.enabled} class="rp-pill rp-pill-gray">Disabled</span>
        <.edit_link
          id="pipeline-flow-open-editor"
          pipeline_id={@flow.pipeline.id}
          can_write?={@flow.can_write?}
        />
      </div>

      <.callout :if={@flow.deleted?} kind={:warning} class="mb-4">
        This pipeline was deleted. The flow shows it as it was.
      </.callout>

      <.flow_view id="pipeline-flow" state={@flow} />
    </Layouts.app>
    """
  end
end
