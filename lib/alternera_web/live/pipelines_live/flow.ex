defmodule AlterneraWeb.PipelinesLive.Flow do
  @moduledoc """
  The flow view of one pipeline as a page, `/pipelines/:id/flow`: its steps
  drawn as a read-only diagram (`PipelinesLive.FlowState`, drawn by
  `PipelinesLive.FlowComponents`), Before, Implementation and After in
  flow order and On error apart, each container (choice, try, cache) a box
  with a lane per branch, and on request the pipelines that wrap it.

  The app's Flow links open the same view as a Workbench tab
  (`Workbench.PipelineFlowItem`); this page is the address to share.

  Reading is open to every member of the pipeline's tenant, as in the
  editor; a member who may write pipelines gets Edit (`FlowEditing`),
  whose changes go into the pipeline's shared draft. A save of the pipeline or of one of
  its wrappers redraws it (the tenant's `pipelines:<id>` topic).

  `/pipelines/new/flow` is a new pipeline's flow (`FlowState.new_pipeline/4`),
  in edit mode on a draft of its own, in any layout; Create saves it and the
  page moves to the created pipeline's flow, in the same layout.
  `?from_exchange=<id>` seeds it from that recorded exchange
  (`PipelineEditorHost.new_pipeline/4`), saying above the flow what the seed
  could not give.

  `?step=<step id>` brings that step into view (`FlowParallel.show_step/3`):
  its card in Parallel or Text, its details on the canvas.

  `?pipeline_layout=` is the layout drawn: `horizontal` or `vertical` (the
  canvas, the `FlowCanvas` hook's), `parallel` or `text` (the editor,
  `FlowParallel`, not offered for an earlier revision).
  With none it is the user's `default_editor_layout` (`FlowParallel.wanted_layout/2`).
  It is one of the app's carried parameters, with `pipeline_tab` below: the page keeps every other
  page's parameters in its `current_uri`, the sidebar carries them all, and
  a link to a flow takes the current address's `pipeline_layout` and `pipeline_tab`
  (`assets/js/hooks/live_link_urls.js`), so a reload, the next pipeline
  and the way back open the layout last picked. A pick reaches the page
  from the hook (`flow_url_layout`) and is patched into the address.

  `?time_range=`, `?time_at=`, `?date_from=`, `?date_to=` and
  `?pipelines_exec_page=` are the Executions tab's window, as everywhere in
  the app (`FlowExecutions`): patched in as it changes, and read on a load.

  `?pipeline_tab=` is the tab shown: `tests`, `alerts`, `executions` or `history`, and
  no parameter for Configuration. A pick is patched in and a load opens it,
  after the window above, so Executions reads with it. An unknown value, or
  a tab this flow does not offer (a new pipeline, Tests, Alerts or Executions at an
  earlier revision, History without its feature), shows Configuration and
  leaves the address. A link to a flow on an exchange or a revision does not
  take a carried tab, and a Workbench tab holds it in the browser's address
  (`Workbench.PipelineFlowItem`), the hook writing it from `data-pipeline-tab`.

  `?execution_preview=` is what Executions previews the execution picked
  against (`FlowExecutionMode`): `draft`, `current` or a revision; none is
  As recorded. Patched in as it changes, and read on a load after the tab.

  `?pipelines_history_page=` and `?pipelines_tests_page=` are the page of
  History's versions (`FlowHistory`) and of the tests (`FlowTests`), kept
  the same way.

  `?revision=<n>` draws the pipeline as it was at that revision
  (`FlowState.read_revision/5`): what an exchange's pipeline ran as, the
  link an exchange's or an execution's Show and Flow open. It says so in
  a callout and links to the pipeline as it is now; a deleted pipeline is
  drawn from its versions (`?tenant_id=` names its tenant).

  `?request_draft=<request id>` opens the draft that request holds of the
  pipeline (`FlowRequestDraft`); a request that holds none, or whose draft is
  discarded while it is open, leads to the pipeline's own flow. The switcher
  beside the name (`FlowVersions`) goes between them.

  What the flow offers to send (`FlowExecutions.replay/3`) opens as a Replay
  tab in the Workbench, or with it off the Replay dialog over the page, whose
  Show on the flow picks the replay on Executions
  (`PipelinesLive.ReplayHost`).
  """

  use AlterneraWeb, :live_view

  import AlterneraWeb.Components.HelpLink, only: [help_link: 1]
  import AlterneraWeb.NotificationHelpers

  import AlterneraWeb.PipelinesLive.FlowComponents,
    only: [flow_view: 1, edit_actions: 1, revision_callout: 1]

  require Logger

  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Pipelines.Triggers
  alias AlterneraWeb.Components.ItemLink
  alias AlterneraWeb.PipelinesLive.ApiSection
  alias AlterneraWeb.PipelinesLive.Editor
  alias AlterneraWeb.PipelinesLive.FlowAlerts
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelinesLive.FlowEditing
  alias AlterneraWeb.PipelinesLive.FlowEvents
  alias AlterneraWeb.PipelinesLive.FlowExecutionMode
  alias AlterneraWeb.PipelinesLive.FlowExecutions
  alias AlterneraWeb.PipelinesLive.FlowFrame
  alias AlterneraWeb.PipelinesLive.FlowHistory
  alias AlterneraWeb.PipelinesLive.FlowParallel
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowRuns
  alias AlterneraWeb.PipelinesLive.FlowSections
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.FlowSummary
  alias AlterneraWeb.PipelinesLive.FlowTestActions
  alias AlterneraWeb.PipelinesLive.FlowTestEditing
  alias AlterneraWeb.PipelinesLive.FlowTests
  alias AlterneraWeb.PipelinesLive.FlowTriggers
  alias AlterneraWeb.PipelinesLive.FlowVersions
  alias AlterneraWeb.PipelinesLive.OtherPipelines
  alias AlterneraWeb.PipelinesLive.ReplayHost
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.Workbench.PipelineFlowItem

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @doc """
  What the assistant is told is selected (`AssistantHook`): the pipeline
  the flow shows, by its id, or a new pipeline by its draft's
  `"new:<uuid>"`, which the agent joins like a saved pipeline's id.
  """
  @spec assistant_page_context(map()) :: keyword()
  # A request's draft is not the pipeline the assistant would read and change.
  def assistant_page_context(%{flow: %{pipeline: %{__metadata__: %{request_draft: %{}}}}}), do: []

  def assistant_page_context(%{flow: %{pipeline: %{id: id}}}) when is_binary(id),
    do: [pipeline_id: id]

  def assistant_page_context(_assigns), do: []

  # The render before the socket connects builds no flow (`flow: nil`): it
  # only finds whether the page may be shown and what it is called
  # (`check/3`), so a missing or forbidden pipeline is refused from it as
  # from the connected mount, and draws the heading and a loading line.
  # The flow is built once, by the connected mount.
  @impl true
  def mount(%{"id" => id} = params, _session, socket) do
    if connected?(socket),
      do: mount_flow(id, params, socket),
      else: mount_static(id, params, socket)
  end

  defp mount_static(id, params, socket) do
    user = socket.assigns.current_user

    case check(id, revision_param(params), request_draft_param(params), socket) do
      {:ok, name} ->
        {:ok,
         socket
         |> assign(:current_scope, user)
         |> assign(
           :current_uri,
           if(new_id?(id), do: "/pipelines/new/flow", else: "/pipelines/#{id}/flow")
         )
         |> assign(:page_title, "Flow: #{name || "New pipeline"}")
         |> assign(:loading_name, name || "New pipeline")
         |> assign(:url_orientation, url_orientation(params, user))
         |> assign(:flow, nil)}

      {:error, reason} ->
        {:ok, refuse(socket, id, reason)}
    end
  end

  # A pipeline whose request holds no draft of it is shown as it is.
  defp refuse(socket, id, :no_draft) do
    Logger.warning("Pipeline flow: the request holds no draft of pipeline #{id}")

    socket
    |> put_flash(:error, "The request holds no draft of this pipeline.")
    |> push_navigate(to: ~p"/pipelines/#{id}/flow")
  end

  defp refuse(socket, _id, message) do
    socket
    |> put_flash(:error, message)
    |> push_navigate(to: ~p"/pipelines")
  end

  defp new_id?("new"), do: true
  defp new_id?("new:" <> _uuid), do: true
  defp new_id?(_id), do: false

  defp mount_flow(id, params, socket) do
    user = socket.assigns.current_user

    # The role checks of the flow's build answer from the memberships the
    # mount read (`:mount_memberships`), not a read each.
    opts = [
      exchange: exchange_param(params),
      seed: FlowState.seed_params(params),
      request_draft: request_draft_param(params),
      memberships: socket.assigns[:mount_memberships]
    ]

    case load(id, revision_param(params), opts, socket) do
      {:ok, flow} ->
        pipeline = flow.pipeline

        # Saves come on the tenant's topic; the draft's changes from its
        # editing session, which this page observes while it runs: before
        # the draft is read, so no change falls between the two. A flow at
        # an earlier revision observes none (`FlowState.observe_draft/2`).
        Phoenix.PubSub.subscribe(Alternera.PubSub, "pipelines:#{pipeline.tenant_id}")
        Phoenix.PubSub.subscribe(Alternera.PubSub, Triggers.tenant_topic(pipeline.tenant_id))

        # Its tests' updates settled, checked or run anywhere: the Tests
        # tab's counts (`FlowTests.refresh_counts/1`).
        Phoenix.PubSub.subscribe(Alternera.PubSub, "pipeline_tests:#{pipeline.tenant_id}")

        # The requests' drafts of it: the switcher, and the one shown.
        Phoenix.PubSub.subscribe(Alternera.PubSub, RequestDraft.topic(pipeline.tenant_id))

        # The API section's drift and examples (`ApiSection.refresh/1`).
        Phoenix.PubSub.subscribe(Alternera.PubSub, ApiDefinitions.topic(pipeline.tenant_id))

        FlowState.observe_draft(flow)

        {:ok,
         socket
         |> assign(:current_scope, user)
         |> assign(
           :current_uri,
           if(FlowState.new?(flow),
             do: "/pipelines/new/flow",
             else: "/pipelines/#{pipeline.id}/flow"
           )
         )
         |> assign(:page_title, flow_title(flow))
         |> assign(:url_orientation, url_orientation(params, user))
         |> assign(
           :flow,
           flow |> url_layout(params, user) |> url_edit(params, socket)
         )}

      {:error, reason} ->
        {:ok, refuse(socket, id, reason)}
    end
  end

  defp flow_title(%{pipeline: pipeline} = flow) do
    if FlowRequestDraft.draft?(flow),
      do: "Draft: #{pipeline.name}",
      else: "Flow: #{pipeline.name || "New pipeline"}"
  end

  # `?request_draft=`: the request whose draft of the pipeline is shown.
  # Anything but a UUID is none.
  defp request_draft_param(%{"request_draft" => id}) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp request_draft_param(_params), do: nil

  # `?exchange=`: the exchange the Preview shows, as the editor's preview
  # or an exchange's executions linked here. Anything but a UUID is none.
  defp exchange_param(%{"exchange" => id}) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp exchange_param(_params), do: nil

  @pipeline_layouts ~w(horizontal vertical parallel text)

  # `?pipeline_layout=`, else the user's default: Parallel or Text draws the
  # editor from the start (`FlowTestEditing.set_layout/3`, which refuses it
  # for an earlier revision); Horizontal and Vertical are
  # the hook's (`url_orientation/2`).
  defp url_layout(flow, params, user) do
    case FlowParallel.wanted_layout(params, user) do
      layout when layout in ["parallel", "text"] ->
        FlowTestEditing.set_layout(flow, layout, user)

      _canvas ->
        flow
    end
  end

  # Configuration opens in edit mode, `?edit=true` (the pipelines list's pen)
  # on any tab. Edit mode joins the draft's session, which only the
  # connected mount builds a flow for, and without an `edit=true` it
  # follows the first render: a busy session does not hold the flow up.
  defp url_edit(flow, params, socket) do
    user = socket.assigns.current_user

    cond do
      params["edit"] == "true" ->
        FlowEditing.open_to_edit(flow, user)

      params["pipeline_tab"] in [nil, ""] ->
        tap(flow, fn _ -> send(self(), :flow_settle_edit) end)

      true ->
        flow
    end
  end

  defp url_orientation(params, user) do
    case FlowParallel.wanted_layout(params, user) do
      layout when layout in ["horizontal", "vertical"] -> layout
      _other -> nil
    end
  end

  # The address as the sidebar carries it: this page's path with every
  # parameter it came with, its own and the other pages'.
  @impl true
  def handle_params(params, uri, socket) do
    %URI{path: path, query: query} = URI.parse(uri)

    {:noreply,
     socket
     |> assign(:current_uri, path <> if(query, do: "?" <> query, else: ""))
     |> follow_execution_params(params)
     |> follow_tab_param(params)
     |> follow_mode_param(params)
     |> patch_followed(params)
     |> follow_step_param(params)
     |> follow_test_param(params)}
  end

  # `?pipeline_test=<test id>` (a link to one test, such as Save as test
  # from an execution elsewhere): Tests opens with that test picked
  # (`FlowTests.open_test/3`), and the parameter leaves the address, as
  # `?step=` does. The address names Tests only when it opened: a new
  # pipeline or an earlier revision has none, and stays on its tab.
  # `?step=`'s own patch, earlier in `handle_params/3`, is replaced by this
  # one, which drops `step` too.
  defp follow_test_param(%{assigns: %{flow: %{}}} = socket, %{"pipeline_test" => id} = params)
       when is_binary(id) do
    if connected?(socket) do
      %URI{path: path} = URI.parse(socket.assigns.current_uri)
      socket = update(socket, :flow, &FlowTests.open_test(&1, id, socket.assigns.current_user))
      rest = Map.drop(params, ["pipeline_test", "id", "step"])

      rest =
        if socket.assigns.flow.details_tab == :tests,
          do: Map.put(rest, "pipeline_tab", "tests"),
          else: Map.delete(rest, "pipeline_tab")

      socket
      |> run_background()
      |> push_patch(
        to: if(rest == %{}, do: path, else: path <> "?" <> URI.encode_query(rest)),
        replace: true
      )
    else
      socket
    end
  end

  defp follow_test_param(socket, _params), do: socket

  # `?step=<step id>` (a link the assistant writes): the step comes into
  # view (`FlowParallel.show_step/3`), on opening or on a patch, and the
  # parameter leaves the address, every other one kept, so a reload does
  # not jump again. The dead render leaves it for the connected one.
  defp follow_step_param(%{assigns: %{flow: %{}}} = socket, %{"step" => step} = params)
       when is_binary(step) do
    if connected?(socket) do
      %URI{path: path} = URI.parse(socket.assigns.current_uri)
      rest = Map.delete(params, "step") |> Map.delete("id")

      socket
      |> update(:flow, &FlowParallel.show_step(&1, step, socket.assigns.current_user))
      |> push_patch(
        to: if(rest == %{}, do: path, else: path <> "?" <> URI.encode_query(rest)),
        replace: true
      )
    else
      socket
    end
  end

  defp follow_step_param(socket, _params), do: socket

  # The Executions tab's time range and page, and History's and Tests'
  # pages, as the address names them.
  defp follow_execution_params(%{assigns: %{flow: %{}}} = socket, params) do
    user = socket.assigns.current_user

    update(socket, :flow, fn flow ->
      flow
      |> FlowExecutions.put_params(params, user)
      |> FlowHistory.put_params(params)
      |> FlowTests.put_params(params)
    end)
  end

  defp follow_execution_params(socket, _params), do: socket

  @url_tabs ~w(tests alerts executions history)

  # `?pipeline_tab=`, as the address names it. Nothing happens for a patch
  # of the page's own, whose tab is already shown. The dead render opens
  # the tab too, so the first paint is right; only a connected page patches.
  # A value that did not hold leaves the address, and that patch finds
  # nothing left to do.
  defp follow_tab_param(%{assigns: %{flow: %{}}} = socket, params) do
    named = Map.get(params, "pipeline_tab")
    tab = if named in @url_tabs, do: named, else: "configuration"

    socket =
      if tab == to_string(socket.assigns.flow.details_tab) do
        socket
      else
        user = socket.assigns.current_user
        socket |> update(:flow, &FlowState.show_details_tab(&1, tab, user)) |> run_background()
      end

    socket
  end

  defp follow_tab_param(socket, _params), do: socket

  # `?execution_preview=`, what Executions previews against
  # (`FlowExecutionMode`), once the tab is shown.
  defp follow_mode_param(%{assigns: %{flow: %{}}} = socket, params) do
    user = socket.assigns.current_user
    socket |> update(:flow, &FlowExecutionMode.put_params(&1, params, user)) |> run_background()
  end

  defp follow_mode_param(socket, _params), do: socket

  # A tab the address named that did not hold leaves it; patched only after
  # the tab and its mode are followed, so no parameter is dropped first.
  defp patch_followed(%{assigns: %{flow: %{}}} = socket, params) do
    if Map.get(params, "pipeline_tab") != nil and connected?(socket),
      do: patch_url_params(socket),
      else: socket
  end

  defp patch_followed(socket, _params), do: socket

  defp tab_param(%{details_tab: :configuration}), do: ""
  defp tab_param(%{details_tab: tab}), do: to_string(tab)

  # The address follows the tab, the Executions window and the pages,
  # keeping the rest of its query: a default is dropped. Only the page does this; a Workbench
  # tab has no address. A pipeline just created is on its way to its own.
  defp patch_url_params(%{assigns: %{flow: %{created: id}}} = socket) when is_binary(id),
    do: socket

  defp patch_url_params(socket) do
    %URI{path: path, query: query} = URI.parse(socket.assigns.current_uri)
    current = URI.decode_query(query || "")

    wanted =
      socket.assigns.flow
      |> FlowExecutions.url_params()
      |> Map.merge(FlowHistory.url_params(socket.assigns.flow))
      |> Map.merge(FlowTests.url_params(socket.assigns.flow))
      |> Map.merge(FlowExecutionMode.url_params(socket.assigns.flow))
      |> Map.put("pipeline_tab", tab_param(socket.assigns.flow))
      |> Enum.reduce(current, fn
        {name, ""}, params -> Map.delete(params, name)
        {name, value}, params -> Map.put(params, name, value)
      end)

    cond do
      wanted == current -> socket
      wanted == %{} -> push_patch(socket, to: path, replace: true)
      true -> push_patch(socket, to: path <> "?" <> URI.encode_query(wanted), replace: true)
    end
  end

  # `?revision=`: the saved state to draw. Anything but a positive integer
  # is none: the pipeline as it is now.
  defp revision_param(%{"revision" => value}) when is_binary(value) do
    case Integer.parse(value) do
      {revision, ""} when revision > 0 -> revision
      _other -> nil
    end
  end

  defp revision_param(_params), do: nil

  # A new pipeline, seeded as `?from_exchange=` says (`FlowState.seed_params/1`),
  # or the one whose draft `"new:<uuid>"` names (a Workbench tab's Open as page).
  # A `revision=` left in the address the list carried over means nothing here.
  defp load("new" <> rest = id, _revision, opts, socket)
       when rest == "" or binary_part(rest, 0, 1) == ":" do
    user = socket.assigns.current_user
    document_id = if id == "new", do: nil, else: id

    case socket.assigns[:current_tenant_id] do
      nil ->
        Logger.warning(
          "Pipeline flow: a new pipeline with no current tenant for #{user && user.id}"
        )

        {:error, "Pick a tenant to create a pipeline in."}

      tenant_id ->
        case FlowState.new_pipeline(tenant_id, user, document_id, opts[:seed]) do
          {:ok, %{can_write?: true} = flow} ->
            {:ok, flow}

          {:ok, _read_only} ->
            Logger.warning(
              "Pipeline flow: #{user && user.id} may not create pipelines in #{tenant_id}"
            )

            {:error, "You may not create pipelines in this tenant."}

          {:error, message} ->
            {:error, message}
        end
    end
  end

  defp load(id, nil, opts, socket) do
    user = socket.assigns.current_user

    with {:ok, pipeline} <- load_pipeline(id, user, [:step_outputs]),
         {:ok, pipeline} <- lay_over(pipeline, opts[:request_draft], user) do
      {:ok, FlowState.build(pipeline, user, opts)}
    end
  end

  # The tab's tenant (`?tenant_id=` when the link names one) is where a
  # deleted pipeline's versions are read; a pipeline that exists is read
  # in its own.
  defp load(id, revision, opts, socket) do
    user = socket.assigns.current_user
    tenant_id = socket.assigns[:current_tenant_id]

    with_revision(id, revision, user, fn uuid ->
      FlowState.read_revision(uuid, revision, user, tenant_id, opts)
    end)
  end

  # `read` on pipeline `id` as a UUID, its errors told as the page tells
  # them.
  defp with_revision(id, revision, user, read) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        case read.(uuid) do
          {:ok, result} ->
            {:ok, result}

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

  # What the render before the socket connects needs (`mount_static/3`):
  # `{:ok, name}` (nil for a new pipeline) when the connected mount's
  # `load/4` would draw the flow, else the `{:error, message}` it would
  # give, logged as it logs it, from the reads that decide it and no more.
  defp check("new" <> rest = id, _revision, _request_id, socket)
       when rest == "" or binary_part(rest, 0, 1) == ":" do
    user = socket.assigns.current_user

    case socket.assigns[:current_tenant_id] do
      nil ->
        Logger.warning(
          "Pipeline flow: a new pipeline with no current tenant for #{user && user.id}"
        )

        {:error, "Pick a tenant to create a pipeline in."}

      tenant_id ->
        check_new(id, tenant_id, user, socket.assigns[:mount_memberships])
    end
  end

  defp check(id, nil, request_id, socket) do
    user = socket.assigns.current_user

    with {:ok, pipeline} <- load_pipeline(id, user, []),
         {:ok, pipeline} <- lay_over(pipeline, request_id, user),
         do: {:ok, pipeline.name}
  end

  defp check(id, revision, _request_id, socket) do
    user = socket.assigns.current_user
    tenant_id = socket.assigns[:current_tenant_id]
    with_revision(id, revision, user, &FlowState.revision_name(&1, revision, user, tenant_id))
  end

  # A new pipeline's draft that ended (`FlowState.new_pipeline/4`'s
  # `:draft_ended`), then whether `user` may create one in `tenant_id`.
  defp check_new(id, tenant_id, user, memberships) do
    ended =
      if id == "new",
        do: :error,
        else: Sessions.ended(Sessions.key(tenant_id, :pipeline, id))

    case ended do
      {:ok, info} ->
        Logger.warning("Pipeline flow: the draft #{id} ended: #{inspect(info)}")
        {:error, FlowParallel.ended_message(info.by, info.outcome)}

      :error ->
        if PipelineWriteAccess.granted?(PipelineWriteAccess.check(user, tenant_id, memberships)) do
          {:ok, nil}
        else
          Logger.warning(
            "Pipeline flow: #{user && user.id} may not create pipelines in #{tenant_id}"
          )

          {:error, "You may not create pipelines in this tenant."}
        end
    end
  end

  # The flow's read loads the saved step outputs, which a read does not
  # select: the flow's Preview takes them (`FlowState.build/3`), in this one
  # read. `check/3`'s loads nothing.
  defp load_pipeline(id, user, load) do
    case Pipeline.get_pipeline(id, actor: user, load: load) do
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

  defp lay_over(pipeline, request_id, user) do
    case FlowRequestDraft.lay_over(pipeline, request_id, user) do
      {:error, reason} when reason != :no_draft -> {:error, "Could not load that draft"}
      laid_or_none -> laid_or_none
    end
  end

  defp not_found?(%{errors: errors}),
    do: Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1))

  defp not_found?(_error), do: false

  # The layout picked (the `FlowCanvas` hook): into the address, beside
  # the parameters it has, so a reload and the links that carry it open the
  # same one.
  @impl true
  def handle_event("flow_url_layout", %{"layout" => layout}, socket)
      when layout in @pipeline_layouts do
    %URI{path: path, query: query} = URI.parse(socket.assigns.current_uri)
    query = (query || "") |> URI.decode_query() |> Map.put("pipeline_layout", layout)
    {:noreply, push_patch(socket, to: path <> "?" <> URI.encode_query(query), replace: true)}
  end

  # The Summary's Settings card (`FlowSummary`), which may change the tab.
  def handle_event("select_node", %{"path" => "pipeline"}, socket) do
    user = socket.assigns.current_user

    {:noreply,
     socket
     |> update(:flow, &FlowTestEditing.open_settings(&1, user))
     |> patch_url_params()
     |> run_background()}
  end

  # A step selected As recorded starts the dry run for its editor's
  # template values (`FlowState.take_dry_run/2`).
  def handle_event("select_node", %{"path" => path}, socket) do
    user = socket.assigns.current_user
    {:noreply, socket |> update(:flow, &FlowState.select(&1, path, user)) |> run_background()}
  end

  def handle_event("close_node", _params, socket) do
    {:noreply,
     socket
     |> update(:flow, &FlowState.deselect/1)
     |> push_event("flow-deselect", %{})}
  end

  def handle_event("details_tab", %{"tab" => tab}, socket) do
    user = socket.assigns.current_user

    {:noreply,
     socket
     |> update(:flow, &FlowTestEditing.show_tab(&1, tab, user))
     |> patch_url_params()
     |> run_background()}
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

  def handle_event("toggle_call", %{"path" => path}, socket) do
    {:noreply,
     socket
     |> update(:flow, &FlowState.toggle_call(&1, path))
     |> push_event("flow-refit", %{})}
  end

  def handle_event("toggle_wrappers", _params, socket) do
    {:noreply,
     socket
     |> update(:flow, &FlowState.toggle_wrappers/1)
     |> push_event("flow-refit", %{})}
  end

  def handle_event("show_wrapper", %{"id" => id}, socket) when is_binary(id) do
    {:noreply,
     socket
     |> update(:flow, &FlowState.show_wrapper(&1, id))
     |> push_event("flow-refit", %{})}
  end

  def handle_event("hide_wrapper", %{"id" => id}, socket) when is_binary(id) do
    {:noreply,
     socket
     |> update(:flow, &FlowState.hide_wrapper(&1, id))
     |> push_event("flow-refit", %{})}
  end

  # Edit mode, the draft and the pipeline's settings (`FlowEvents`).
  def handle_event(event, params, socket) do
    user = socket.assigns.current_user

    {:noreply,
     socket
     |> update(:flow, &FlowEvents.handle(event, params, &1, user))
     |> follow_created()
     |> patch_url_params()
     |> run_background()}
  end

  # A new pipeline just created: its own flow, at its own address, in the
  # layout it was created in.
  defp follow_created(%{assigns: %{flow: %{created: id}}} = socket) when is_binary(id) do
    socket
    |> put_flash(:info, FlowParallel.created_message(socket.assigns.flow))
    |> push_navigate(to: created_path(socket, id))
  end

  defp follow_created(socket), do: socket

  # The new pipeline's flow, in the layout this one shows and under the
  # tenant its link named: without `tenant_id` the new flow would look the
  # pipeline up in the session's tenant, another one when the link named
  # its own.
  defp created_path(socket, id) do
    %URI{query: query} = URI.parse(socket.assigns.current_uri)
    params = URI.decode_query(query || "")

    layout =
      case socket.assigns.flow.layout do
        :canvas -> params["pipeline_layout"]
        layout -> Atom.to_string(layout)
      end

    case Enum.reject(
           [pipeline_layout: layout, tenant_id: params["tenant_id"]],
           &is_nil(elem(&1, 1))
         ) do
      [] -> ~p"/pipelines/#{id}/flow"
      kept -> ~p"/pipelines/#{id}/flow?#{kept}"
    end
  end

  # What runs off this process when it is due: the Preview's dry run
  # (`FlowState.take_dry_run/2`: the drawn pipeline changed) and the Tests
  # run (`FlowTests.take_run/1`: the flow just opened, or the drawn
  # pipeline changed, on any tab).
  defp run_background(socket) do
    user = socket.assigns.current_user
    {flow, dry_run} = FlowState.take_dry_run(socket.assigns.flow, user)
    {flow, tests} = FlowTests.take_run(flow)
    {flow, run} = FlowRuns.take(flow, user)
    {flow, jobs} = FlowTestActions.take(flow, user)
    {flow, replay} = FlowExecutions.take_replay(flow)

    socket
    |> assign(:flow, flow)
    |> then(&if(replay, do: open_replay(&1, replay), else: &1))
    |> then(&if(dry_run, do: start_async(&1, :flow_dry_run, dry_run), else: &1))
    |> then(&if(tests, do: start_async(&1, :flow_tests, tests), else: &1))
    |> then(&if(run, do: start_async(&1, :flow_run_step, run), else: &1))
    |> then(&Enum.reduce(jobs, &1, fn {name, fun}, socket -> start_async(socket, name, fun) end))
  end

  defp open_replay(socket, ask) do
    ReplayHost.ask(socket, ask)
  end

  @impl true
  def handle_async(:flow_tests, result, socket),
    do: {:noreply, update(socket, :flow, &FlowTests.ran(&1, result))}

  def handle_async(:flow_dry_run, result, socket),
    do: {:noreply, update(socket, :flow, &FlowState.dry_ran(&1, result))}

  # A stored test run or a staleness check (`FlowTestActions`).
  def handle_async(name, result, socket)
      when name in [:flow_tests_saved, :flow_tests_staleness] do
    user = socket.assigns.current_user
    {:noreply, update(socket, :flow, &FlowTestActions.done(&1, name, result, user))}
  end

  # A step's call (`FlowRuns`): its output read again, and the dry run
  # that follows started.
  def handle_async(:flow_run_step, result, socket) do
    user = socket.assigns.current_user
    {:noreply, socket |> update(:flow, &FlowRuns.ran(&1, result, user)) |> run_background()}
  end

  # The Alerts panel changed a rule or an alert (`AlertsHere`): the marks
  # and the count read again.
  @impl true
  def handle_info(
        {:alerts_here_changed, :pipeline, id},
        %{assigns: %{flow: %{pipeline: pipeline}}} = socket
      ) do
    if to_string(pipeline.id) == id,
      do: {:noreply, update(socket, :flow, &FlowAlerts.reload(&1, socket.assigns.current_user))},
      else: {:noreply, socket}
  end

  def handle_info({:pipeline_changed, _tenant_id, id, meta} = message, socket) do
    tell_editors(socket, message)

    if to_string(id) in FlowState.pipeline_ids(socket.assigns.flow) do
      user = socket.assigns.current_user
      flow = FlowState.follow_saved(socket.assigns.flow, id, meta, user)
      {:noreply, socket |> assign(:flow, flow) |> run_background()}
    else
      {:noreply, socket}
    end
  end

  # A request's draft saved, taken or discarded: the switcher and the group
  # of its tests, or the draft shown. Discarded, that one leads to the
  # pipeline's own flow.
  def handle_info({event, _tenant_id, _id, meta} = message, socket)
      when event in [:request_draft_changed, :request_draft_deleted] do
    flow = socket.assigns.flow

    case FlowState.follow_request_draft(flow, message, socket.assigns.current_user) do
      {:ok, flow} ->
        {:noreply, socket |> assign(:flow, flow) |> run_background()}

      {:pipeline, own} ->
        FlowState.observe_draft(own)
        path = created_path(socket, own.pipeline.id)
        join = if String.contains?(path, "?"), do: "&", else: "?"

        {:noreply,
         socket
         |> notify_success(FlowRequestDraft.kept_test_message(flow, meta))
         |> assign(flow: own, page_title: flow_title(own))
         |> run_background()
         |> push_patch(to: path <> join <> "pipeline_tab=tests", replace: true)}

      :gone ->
        {:noreply,
         socket
         |> assign(:flow_gone?, true)
         |> put_flash(:info, FlowRequestDraft.gone_message(flow, meta))
         |> push_navigate(to: created_path(socket, flow.pipeline.id))}
    end
  end

  # The tenant's triggers changed: the Triggers sheet reads its own again.
  def handle_info({:triggers_changed, tenant_id}, socket) do
    flow = socket.assigns.flow

    if to_string(tenant_id) == to_string(flow.tenant_id) do
      {:noreply, assign(socket, :flow, FlowTriggers.refresh(flow, socket.assigns.current_user))}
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

  # The draft's editing session went down (`Editing.SessionWatch`): the
  # flow joins it again or reads it again (`FlowEditing.session_down/4`).
  def handle_info({:editing_observed_down, key, {:session_down, pid, reason}}, socket) do
    if key == FlowState.draft_key(socket.assigns.flow) do
      user = socket.assigns.current_user

      {:noreply,
       socket
       |> update(:flow, &FlowEditing.session_down(&1, pid, reason, user))
       |> run_background()}
    else
      {:noreply, socket}
    end
  end

  # Who is in the draft, or what it changed: the canvas's chips and marks.
  def handle_info({:editing_observed_presence, key}, socket) do
    if key == FlowState.draft_key(socket.assigns.flow) do
      {:noreply, update(socket, :flow, &FlowState.follow_presence/1)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:flow_follow_draft, key}, socket) do
    if key == FlowState.draft_key(socket.assigns.flow) do
      user = socket.assigns.current_user

      {:noreply,
       socket |> update(:flow, &FlowEditing.follow_scheduled(&1, user)) |> run_background()}
    else
      {:noreply, socket}
    end
  end

  # A new pipeline's draft ended. Looked at again once what is already in
  # the mailbox has run: this page's own Create or Discard arrives after the
  # session's word on it.
  def handle_info({:editing_observed_ended, key, info}, socket) do
    if key == FlowState.draft_key(socket.assigns.flow),
      do: send(self(), {:flow_draft_ended, key, info})

    {:noreply, socket}
  end

  def handle_info({:flow_draft_ended, key, info}, socket) do
    flow = socket.assigns.flow

    if key != FlowState.draft_key(flow) or is_binary(flow.created) or socket.assigns[:flow_gone?] do
      {:noreply, socket}
    else
      {flow, actions} = FlowParallel.ended(flow, info)
      {:noreply, socket |> assign(:flow, flow) |> parallel_actions(actions)}
    end
  end

  def handle_info({:pipelines_deleted, _tenant_id, ids, _meta} = message, socket) do
    tell_editors(socket, message)
    ids = Enum.map(ids, &to_string/1)

    if to_string(socket.assigns.flow.pipeline.id) in ids do
      {:noreply, update(socket, :flow, &%{&1 | deleted?: true})}
    else
      {:noreply, socket}
    end
  end

  # A step's configuration saved from the details (`FlowStepEditor`): into
  # the draft, which no topic announces, or to the pipeline.
  def handle_info(:flow_settle_edit, socket) do
    {:noreply, update(socket, :flow, &FlowEditing.settle(&1, socket.assigns.current_user))}
  end

  def handle_info(:flow_step_saved, socket) do
    {:noreply,
     socket
     |> update(:flow, &FlowState.refresh(&1, socket.assigns.current_user))
     |> run_background()}
  end

  # The test's editor in the details column (`FlowTestSidebar`).
  def handle_info({:flow_test_editor, session, message}, socket) do
    user = socket.assigns.current_user

    {:noreply,
     socket
     |> update(:flow, &FlowTestEditing.message(&1, session, message, user))
     |> patch_url_params()
     |> run_background()}
  end

  # The Parallel layout's editor (`FlowParallel`): its messages, as the
  # Pipelines page takes its editor's. The tenant's topic carries
  # compilation results too; this page has no use for them.
  # A release changes what is live, not what these pages show: the stored
  # pipelines stay as they were.
  def handle_info({:pipelines_released, _tenant_id}, socket), do: {:noreply, socket}

  # A pipeline test's update settled, checked or run anywhere: the Tests
  # tab's counts are read again.
  def handle_info(message, socket)
      when is_tuple(message) and
             elem(message, 0) in [
               :pipeline_test_updates_changed,
               :pipeline_test_staleness_complete,
               :pipeline_test_run
             ],
      do: {:noreply, refresh_test_counts(socket, message)}

  # A definition or an example saved in the tenant: the API section under
  # the canvas and the one in the editor's Details column read their drift
  # and examples again.
  def handle_info({:api_definitions_changed, tenant_id}, socket) do
    %{tenant_id: flow_tenant, pipeline: pipeline} = socket.assigns.flow

    if to_string(tenant_id) == to_string(flow_tenant) do
      ApiSection.refresh(ApiSection.section_id("pipeline-flow"))
      FlowSummary.refresh("pipeline-flow")
      if pipeline.id, do: ApiSection.refresh(ApiSection.editor_section_id("", pipeline.id))
    end

    {:noreply, socket}
  end

  def handle_info(message, socket) do
    user = socket.assigns.current_user

    case FlowParallel.message(socket.assigns.flow, message, user) do
      :unhandled ->
        {:noreply, socket}

      {flow, actions} ->
        socket = assign(socket, :flow, flow)
        {:noreply, socket |> parallel_actions(actions) |> run_background()}
    end
  end

  # The flow's open editors read their lists of the other pipelines again
  # (`OtherPipelines`). Another tenant's change is dropped here:
  # `changed_ids/2` compares the tenant.
  defp tell_editors(socket, message) do
    flow = socket.assigns.flow

    case OtherPipelines.changed_ids(message, flow.tenant_id) do
      nil -> :ok
      ids -> OtherPipelines.tell_flow(flow, "pipeline-flow", ids)
    end
  end

  defp parallel_actions(socket, actions) do
    user = socket.assigns.current_user

    Enum.reduce(actions, socket, fn
      {:forward, message}, socket ->
        send_update(Editor,
          id: FlowParallel.editor_id(socket.assigns.flow),
          editing_message: message
        )

        socket

      :refresh, socket ->
        update(socket, :flow, &FlowState.refresh(&1, user))

      :created, socket ->
        follow_created(socket)

      {:gone, level, message}, socket ->
        socket
        |> assign(:flow_gone?, true)
        |> put_flash(level, message)
        |> push_navigate(to: ~p"/pipelines")

      {:preview, choice}, socket ->
        update(socket, :flow, &FlowState.set_preview_source(&1, choice, user))

      {:notify, :error, message}, socket ->
        notify_error(socket, message)

      {:notify, _level, message}, socket ->
        notify_success(socket, message)
    end)
  end

  # The pipeline's own changes are in its draft, which the tab opens too; a
  # new one's, and a test's on the flow, are this page's alone.
  defp no_tab_why(flow) do
    cond do
      FlowState.new?(flow) -> "Create the pipeline first"
      FlowTestEditing.dirty?(flow) -> "Save or discard the test's changes first"
      true -> nil
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      page={:workspace}
      flash={@flash}
      current_scope={@current_scope}
      current_user={@current_user}
      user_tenants={@user_tenants}
      environment_picker={assigns[:environment_picker]}
      default_tenant_id={@default_tenant_id}
      static_changed?={@static_changed?}
      alerts_count={assigns[:alerts_count]}
      current_uri={@current_uri}
      active_section={:pipelines}
      persistent_notifications={@persistent_notifications}
      fill
    >
      <:sections
        title={(@flow && @flow.pipeline.name) || assigns[:loading_name] || "New pipeline"}
        kind="Pipeline"
      >
        <.live_component module={FlowSections} id="pipeline-flow" flow={@flow} />
        <.live_component
          module={FlowSummary}
          id={FlowSummary.summary_id("pipeline-flow")}
          flow_id="pipeline-flow"
          flow={@flow}
          current_user={@current_user}
        />
      </:sections>
      <:heading :let={crumbs} crumbs={[{"Pipelines", ~p"/pipelines"}]}>
        <.flow_heading
          name={(@flow && @flow.pipeline.name) || assigns[:loading_name] || "New pipeline"}
          crumbs={crumbs}
          enabled={@flow == nil or @flow.pipeline.enabled}
          flow={@flow}
        />
      </:heading>
      <:actions :if={@flow}>
        <FlowComponents.frame_presence
          :if={FlowComponents.frame_presence?(@flow)}
          id="pipeline-flow"
          state={@flow}
        />
        <FlowFrame.bar_actions id="pipeline-flow" state={@flow} current_user={@current_user} />
        <ItemLink.open_in_workbench
          id="pipeline-flow-open-in-workbench"
          item={PipelineFlowItem.storage_key(@flow)}
          disabled_why={no_tab_why(@flow)}
          compact
        />
      </:actions>

      <%= if @flow do %>
        <.callout :if={@flow.deleted?} kind={:warning} class="mx-4 my-3">
          This pipeline was deleted. The flow shows it as it was.
        </.callout>

        <.callout
          :if={@flow.seed_notice}
          id="pipeline-flow-seed-notice"
          kind={:warning}
          size={:sm}
          class="mx-4 my-3"
        >
          {@flow.seed_notice}
        </.callout>

        <.revision_callout
          id="pipeline-flow-revision"
          revision={FlowExecutionMode.callout_revision(@flow)}
          pipeline_id={@flow.pipeline.id}
          current_user={@current_user}
          class="mx-4 my-3"
        />

        <.flow_view
          id="pipeline-flow"
          state={@flow}
          current_user={@current_user}
          sync_url="page"
          url_orientation={@url_orientation}
          presence_in_frame?
        />
        <%!-- The page's foot: the status and the preview's exchange, and,
             as the Workbench's footer, Save and Discard, the first
             rightmost. --%>
        <div id="pipeline-flow-foot" class="alternera-flow-foot">
          <FlowFrame.status id="pipeline-flow" state={@flow} current_user={@current_user} />
          <div
            :if={FlowComponents.edit_actions?(@flow)}
            id="pipeline-flow-actions"
            class="ml-auto flex max-w-full flex-row-reverse flex-wrap items-center gap-2 max-sm:w-full"
          >
            <.edit_actions id="pipeline-flow" state={@flow} />
          </div>
        </div>
      <% else %>
        <%!-- Before the socket connects there is no flow yet (`mount/3`):
             the heading and a loading line. --%>
        <p
          id="pipeline-flow-loading"
          class="px-4 py-3 text-sm text-gray-500 dark:text-gray-300"
        >
          Loading…
        </p>
      <% end %>
    </Layouts.app>
    """
  end

  attr :name, :string, required: true
  attr :crumbs, :list, required: true
  attr :enabled, :boolean, default: true
  attr :flow, :map, default: nil, doc: "nil before the socket connects"

  defp flow_heading(assigns) do
    ~H"""
    <.page_heading title={@name} crumbs={@crumbs}>
      <.help_link topic={:pipeline_flow} />
      <FlowVersions.switcher :if={@flow} id="pipeline-flow" state={@flow} />
      <span :if={not @enabled} class="alternera-pill alternera-pill-gray shrink-0">Disabled</span>
    </.page_heading>
    """
  end

  defp refresh_test_counts(socket, message) do
    flow = socket.assigns.flow

    if FlowTests.concerns?(flow, message),
      do: assign(socket, :flow, FlowTests.refresh_counts(flow)),
      else: socket
  end
end
