defmodule AlterneraProxyWeb.PipelinesLive.Flow do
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

  `?revision=<n>` draws the pipeline as it was at that revision
  (`FlowState.read_revision/5`): what an exchange's pipeline ran as, the
  link an exchange's or an execution's Show and Flow open. It says so in
  a callout and links to the pipeline as it is now; a deleted pipeline is
  drawn from its versions (`?tenant_id=` names its tenant).
  """

  use AlterneraProxyWeb, :live_view

  import AlterneraProxyWeb.Components.HelpLink, only: [help_link: 1]

  import AlterneraProxyWeb.PipelinesLive.FlowComponents,
    only: [flow_view: 1, edit_link: 1, revision_callout: 1]

  require Logger

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.PipelinesLive.FlowState

  on_mount {AlterneraProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(%{"id" => id} = params, _session, socket) do
    user = socket.assigns.current_user

    opts = [exchange: exchange_param(params), view: view_param(params)]

    case load(id, revision_param(params), opts, socket) do
      {:ok, flow} ->
        pipeline = flow.pipeline

        # Saves come on the tenant's topic; the draft's changes from its
        # editing session, which this page observes while it runs: before
        # the draft is read, so no change falls between the two. A flow at
        # an earlier revision observes none (`FlowState.observe_draft/2`).
        if connected?(socket) do
          Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "pipelines:#{pipeline.tenant_id}")
          FlowState.observe_draft(flow)
        end

        {:ok,
         socket
         |> assign(:current_scope, user)
         |> assign(:current_uri, "/pipelines/#{pipeline.id}/flow")
         |> assign(:page_title, "Flow: #{pipeline.name}")
         |> assign(:flow, flow)}

      {:error, message} ->
        {:ok,
         socket
         |> put_flash(:error, message)
         |> push_navigate(to: ~p"/pipelines")}
    end
  end

  # `?exchange=`: the exchange the Preview shows, as the editor's preview
  # or an exchange's executions linked here. Anything but a UUID is none.
  defp exchange_param(%{"exchange" => id}) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp exchange_param(_params), do: nil

  # `?view=preview`: linked from another flow's Preview, it opens on its own.
  defp view_param(%{"view" => "preview"}), do: :preview
  defp view_param(_params), do: :configuration

  # `?revision=`: the saved state to draw. Anything but a positive integer
  # is none: the pipeline as it is now.
  defp revision_param(%{"revision" => value}) when is_binary(value) do
    case Integer.parse(value) do
      {revision, ""} when revision > 0 -> revision
      _other -> nil
    end
  end

  defp revision_param(_params), do: nil

  defp load(id, nil, opts, socket) do
    user = socket.assigns.current_user

    with {:ok, pipeline} <- load_pipeline(id, user) do
      {:ok, FlowState.build(pipeline, user, opts)}
    end
  end

  # The tab's tenant (`?tenant_id=` when the link names one) is where a
  # deleted pipeline's versions are read; a pipeline that exists is read
  # in its own.
  defp load(id, revision, opts, socket) do
    user = socket.assigns.current_user
    tenant_id = socket.assigns[:current_tenant_id]

    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        case FlowState.read_revision(uuid, revision, user, tenant_id, opts) do
          {:ok, flow} ->
            {:ok, flow}

          {:error, :not_found} ->
            Logger.warning(
              "Pipeline flow: revision #{revision} of pipeline #{id} not found for " <>
                "#{user && user.id}"
            )

            {:error, "Pipeline not found"}

          {:error, error} ->
            Logger.error(
              "Pipeline flow: failed to load revision #{revision} of pipeline #{id}: " <>
                inspect(error)
            )

            {:error, "Could not load that pipeline"}
        end

      :error ->
        Logger.warning("Pipeline flow: #{inspect(id)} is not a pipeline id")
        {:error, "Pipeline not found"}
    end
  end

  defp load_pipeline(id, user) do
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
    user = socket.assigns.current_user
    {:noreply, update(socket, :flow, &FlowState.select(&1, path, user))}
  end

  def handle_event("close_node", _params, socket) do
    {:noreply,
     socket
     |> update(:flow, &FlowState.deselect/1)
     |> push_event("flow-deselect", %{})}
  end

  def handle_event("details_tab", %{"tab" => tab}, socket) do
    user = socket.assigns.current_user
    {:noreply, update(socket, :flow, &FlowState.show_details_tab(&1, tab, user))}
  end

  # The "Preview against" selector and the last match's refresh.
  def handle_event("set_preview_source", %{"source" => source}, socket) do
    user = socket.assigns.current_user
    {:noreply, update(socket, :flow, &FlowState.set_preview_source(&1, source, user))}
  end

  def handle_event("refresh_last_match", _params, socket) do
    user = socket.assigns.current_user
    {:noreply, update(socket, :flow, &FlowState.refresh_last_match(&1, user))}
  end

  def handle_event("toggle_calls", _params, socket) do
    {:noreply,
     socket
     |> update(:flow, &FlowState.toggle_calls/1)
     |> push_event("flow-refit", %{})}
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
      # An editing session opened since is observed from now on.
      FlowState.observe_draft(socket.assigns.flow)
      flow = FlowState.refresh(socket.assigns.flow, socket.assigns.current_user)
      {:noreply, assign(socket, :flow, flow)}
    else
      {:noreply, socket}
    end
  end

  # The draft changed in its editing session: drawn again from it once
  # the changes stop coming (`FlowState.schedule_follow/1`).
  def handle_info({:editing_observed, key}, socket) do
    if key == FlowState.draft_key(socket.assigns.flow) do
      {:noreply, update(socket, :flow, &FlowState.schedule_follow/1)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:flow_follow_draft, key}, socket) do
    if key == FlowState.draft_key(socket.assigns.flow) do
      user = socket.assigns.current_user
      {:noreply, update(socket, :flow, &FlowState.follow_scheduled(&1, user))}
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

  # A step's configuration saved from the details (`FlowStepEditor`): into
  # the draft, which no topic announces, or to the pipeline.
  def handle_info(:flow_step_saved, socket) do
    {:noreply, update(socket, :flow, &FlowState.refresh(&1, socket.assigns.current_user))}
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
        <span :if={not @flow.pipeline.enabled} class="ap-pill ap-pill-gray">Disabled</span>
        <.edit_link
          :if={not @flow.deleted?}
          id="pipeline-flow-open-editor"
          pipeline_id={@flow.pipeline.id}
          can_write?={@flow.can_write?}
          exchange_id={FlowState.link_exchange(@flow)}
        />
      </div>

      <.callout :if={@flow.deleted?} kind={:warning} class="mb-4">
        This pipeline was deleted. The flow shows it as it was.
      </.callout>

      <.revision_callout
        id="pipeline-flow-revision"
        revision={@flow.revision}
        pipeline_id={@flow.pipeline.id}
      />

      <.flow_view id="pipeline-flow" state={@flow} current_user={@current_user} />
    </Layouts.app>
    """
  end
end
