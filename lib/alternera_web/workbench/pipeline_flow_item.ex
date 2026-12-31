defmodule AlterneraWeb.Workbench.PipelineFlowItem do
  @moduledoc """
  A pipeline's flow as a Workbench item (`AlterneraWeb.Workbench.Item`),
  keyed `"pipeline-flow:<pipeline id>"`: the diagram of the flow
  page (`PipelinesLive.Flow`), in a tab. Every Flow link of the app opens
  it (`item_link`, `PipelinesLive.FlowComponents.workbench_key/1`):
  the pipelines list's rows, the editor's heading, the Pipeline Executions'
  cards and a Call step's callee, and inside a flow a wrapper's name and a
  Call step's details.

  The state is a `PipelinesLive.FlowState`, read when the tab opens as the
  user in the tab's tenant, and again each time the tab is shown: a save,
  or a change to the user's draft, made in the editor's tab meanwhile is
  in it. Picking a step, closing its details and drawing the wrappers
  change the state here and send it to the Workbench, so switching away and
  back keeps them; the pan, zoom and orientation are the browser's
  (`FlowCanvas`).

  The tab has no address of its own, but the page under the Workbench does:
  the flow's layout and details tab are kept there (`?pipeline_layout=`,
  `?pipeline_tab=`, written by `FlowCanvas`, read back as `ctx.page_url`), so
  a tab opens on them, and so is Executions' time range, the app's shared
  `time_range` and its siblings. A flow opened on an exchange or a revision
  takes no tab from the page. A list's page is not kept there: it is this
  tab's state.

  The footer holds Save and Discard while editing, and a test's Save,
  Discard and Done while it is edited (`FlowComponents.edit_actions/1`),
  beside the Workbench's Close.

  What the flow offers to send opens as a Replay tab (`Workbench.ReplayItem`),
  naming the pipeline; its Show on the flow comes back as an open of this tab
  on Executions, and the Replay tab stays.

  `"new"` opens a new pipeline's flow (`FlowState.new_pipeline/4`), keyed
  `"pipeline-flow:new:<uuid>"` by its draft, which a reload opens again, in
  the layout the page's address or the user's default names; asked for again
  it is the tab already open. `"new?from_exchange=<exchange id>"`
  (`FlowComponents.new_workbench_key/1`) seeds it from a recorded exchange,
  the callout above the flow saying what the seed could not give; asked for
  again with the same seed it is that tab. Create saves it and the tab becomes the created
  pipeline's, in the same layout: the canvas's through `{:flow_created,
  state}`, the editor's in Parallel and Text through `FlowParallel.message/3`
  (`:created`), a `:rekey` either way. So does someone else's Create, and
  their Discard closes the tab, when told (`{:editing_observed_ended, _, _}`)
  or, for a tab that was not drawn, when it is shown again.

  `pipeline_tab=executions` beside an exchange, a link from that exchange,
  opens on Executions with its execution picked; a tab already open goes
  there when next drawn (`tab_asked`).

  `"<pipeline id>?edit=true"`, the pipelines list's pen, opens it in edit
  mode, on Configuration (`FlowEditing.open_to_edit/2`); a tab already open
  goes into it when it is next drawn (`edit_asked?`). Every other link opens
  it to be looked at.

  `step=<step id>` beside the id (`FlowComponents.workbench_key/3`'s
  `step:`, the links the assistant writes) brings that step into view once
  the tab is drawn (`FlowParallel.show_step/3`, `step_asked`).

  `"<pipeline id>?revision=<n>"` opens the pipeline as it was at that
  revision (`FlowState.read_revision/5`), read only: a tab of its own,
  keyed with the revision, beside the pipeline's current flow.

  `"<pipeline id>?request_draft=<request id>"` opens the draft that request
  holds of the pipeline (`PipelinesLive.FlowRequestDraft`): a tab of its own,
  beside the pipeline's current flow, `pipeline_tab=tests` on its Tests. It
  closes when the draft is discarded.

  `"<pipeline id>?compare=<a>,<b>"`, the release comparison's Open on
  canvas (`ReleaseCompareItem`), opens History comparing the two revisions
  (`FlowHistory.toggle_compare/3`); a tab already open does so when next
  drawn (`compare_asked`).
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger

  import AlterneraWeb.PipelinesLive.FlowComponents,
    only: [flow_view: 1, revision_callout: 1]

  alias Alternera.Pipelines.CalledDrafts
  alias Alternera.Pipelines.CallTargets
  alias AlterneraWeb.PipelinesLive.ApiSection
  alias AlterneraWeb.PipelinesLive.Editor
  alias AlterneraWeb.PipelinesLive.FlowAlerts
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelinesLive.FlowEditing
  alias AlterneraWeb.PipelinesLive.FlowEvents
  alias AlterneraWeb.PipelinesLive.FlowExecutionMode
  alias AlterneraWeb.PipelinesLive.FlowExecutions
  alias AlterneraWeb.PipelinesLive.FlowHistory
  alias AlterneraWeb.PipelinesLive.FlowParallel
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowRuns
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.FlowSummary
  alias AlterneraWeb.PipelinesLive.FlowTestActions
  alias AlterneraWeb.PipelinesLive.FlowTestEditing
  alias AlterneraWeb.PipelinesLive.FlowTests
  alias AlterneraWeb.PipelinesLive.FlowTriggers
  alias AlterneraWeb.PipelinesLive.OtherPipelines
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ReplayItem

  @log "Workbench.PipelineFlowItem"

  # ---- Item ----------------------------------------------------------------

  @impl AlterneraWeb.Workbench.Item
  def type, do: "pipeline-flow"

  # The flow is edited here and its canvas needs the height: like an
  # editor, its frame is pinned at the top of the window from the first
  # tab (`Tabs.at_top?/1`), not where a viewer's lone tab was centred.
  @impl AlterneraWeb.Workbench.Item
  def pins_frame?, do: true

  @impl AlterneraWeb.Workbench.Item
  def valid_id?("new"), do: true
  def valid_id?("new?" <> _seed), do: true
  def valid_id?("new:" <> uuid), do: uuid?(uuid)

  def valid_id?(id) do
    {uuid, exchange, revision} = split_id(id)
    request_id = request_draft(id)

    uuid?(uuid) and (is_nil(exchange) or uuid?(exchange)) and revision != :invalid and
      (is_nil(request_id) or uuid?(request_id))
  end

  defp uuid?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  # The pipeline's id, the exchange the flow previews and the revision it
  # draws, from `"<id>?exchange=<exchange id>&revision=<n>"`
  # (`FlowComponents.workbench_key/3`); `:invalid` for a revision that is
  # not a positive integer. An older key's `view=preview` is ignored: the
  # Preview tab is Configuration's now.
  defp split_id(id) do
    case String.split(id, "?", parts: 2) do
      [uuid, query] ->
        query = URI.decode_query(query)
        {uuid, query["exchange"], parse_revision(query["revision"])}

      [uuid] ->
        {uuid, nil, nil}
    end
  end

  # The request whose draft of the pipeline the tab shows.
  defp request_draft(id), do: id_query(id)["request_draft"]

  defp tests?(id), do: id_query(id)["pipeline_tab"] == "tests"

  defp edit?(id), do: id_query(id)["edit"] == "true"

  # The two revisions `compare=<a>,<b>` names, or nil.
  defp compare(id) do
    with value when is_binary(value) <- id_query(id)["compare"],
         [a, b] <- String.split(value, ","),
         a when is_integer(a) <- parse_revision(a),
         b when is_integer(b) and b != a <- parse_revision(b) do
      [a, b]
    else
      _none -> nil
    end
  end

  defp put_compare_asked(state, id) do
    case compare(id) do
      nil -> state
      revisions -> Map.put(state, :compare_asked, revisions)
    end
  end

  # `step=<step id>`: a step brought into view once the tab is drawn
  # (`FlowParallel.show_step/3`).
  defp put_step_asked(state, id) do
    case id_query(id)["step"] do
      step when is_binary(step) and step != "" -> Map.put(state, :step_asked, step)
      _none -> state
    end
  end

  defp executions?(id), do: id_query(id)["pipeline_tab"] == "executions"

  # `pipeline_tab=history`: a link from a task or a request to the
  # revisions saved for it.
  defp history?(id), do: id_query(id)["pipeline_tab"] == "history"

  defp id_query(id) do
    case String.split(id, "?", parts: 2) do
      [_uuid, query] -> URI.decode_query(query)
      [_uuid] -> %{}
    end
  end

  defp parse_revision(nil), do: nil

  defp parse_revision(value) do
    case Integer.parse(value) do
      {revision, ""} when revision > 0 -> revision
      _other -> :invalid
    end
  end

  @impl AlterneraWeb.Workbench.Item
  # The flow page reads the parameters the key has, but for the two revisions
  # compared: it opens History, where they are picked.
  def path("new:" <> _uuid), do: nil

  def path(id) do
    {pipeline_id, query} =
      case String.split(id, "?", parts: 2) do
        [pipeline_id, query] -> {pipeline_id, query |> URI.query_decoder() |> Enum.to_list()}
        [pipeline_id] -> {pipeline_id, []}
      end

    query =
      Enum.map(query, fn
        {"compare", _revisions} -> {"pipeline_tab", "history"}
        param -> param
      end)

    {"/pipelines/#{pipeline_id}/flow", query}
  end

  @impl AlterneraWeb.Workbench.Item
  def load("new" <> _rest = id, %{current_user: user, tenant_id: tenant_id} = ctx) do
    {document_id, seed} = new_id(id)

    case FlowState.new_pipeline(tenant_id, user, document_id, seed) do
      {:ok, %{can_write?: true} = state} ->
        {:ok, state |> Map.put(:fresh?, true) |> page_layout(page_query(ctx), user)}

      {:ok, _read_only} ->
        {:error, "may not create pipelines in tenant #{tenant_id}"}

      {:error, message} ->
        {:error, message}
    end
  end

  def load(id, %{current_user: user, tenant_id: tenant_id} = ctx) do
    {uuid, exchange, revision} = split_id(id)
    opts = [exchange: exchange, request_draft: request_draft(id)]

    read =
      if is_integer(revision),
        do: FlowState.read_revision(uuid, revision, user, tenant_id, opts),
        else: FlowState.read(uuid, user, tenant_id, opts)

    case read do
      {:ok, state} ->
        query = page_query(ctx)

        state =
          state
          |> Map.put(:fresh?, true)
          |> Map.put(:executions_window, FlowExecutions.window_from_params(query, user))
          |> page_layout(query, user)

        state = state |> put_compare_asked(id) |> put_step_asked(id)

        {:ok, opened(state, id, exchange || revision, query, user)}

      {:error, :not_found} ->
        {:error, "not readable in tenant #{tenant_id}"}

      {:error, :no_draft} ->
        {:error, "the request holds no draft of the pipeline"}

      {:error, error} ->
        {:error, error}
    end
  end

  # The flow as the id asks it opened: to edit, on Executions or History,
  # at an exchange or revision, or as the page's query says.
  defp opened(state, id, pinned, query, user) do
    cond do
      edit?(id) ->
        FlowEditing.open_to_edit(state, user)

      executions?(id) ->
        FlowState.show_details_tab(state, "executions", user)

      history?(id) ->
        state |> FlowEditing.settle(user) |> FlowState.show_details_tab("history", user)

      tests?(id) ->
        state |> FlowEditing.settle(user) |> FlowState.show_details_tab("tests", user)

      pinned ->
        FlowEditing.settle(state, user)

      true ->
        state
        |> page_tab(query, user)
        |> FlowExecutionMode.put_params(query, user)
        |> FlowEditing.settle(user)
    end
  end

  # A new pipeline's draft document id (none for one not started yet) and
  # its seed (`"new?from_exchange=<id>"`, `FlowState.seed_params/1`).
  defp new_id("new"), do: {nil, %{}}
  defp new_id("new?" <> query), do: {nil, FlowState.seed_params(URI.decode_query(query))}
  defp new_id("new:" <> _uuid = document_id), do: {document_id, %{}}

  # The page's address's parameters (`ctx.page_url`), which the Workbench
  # holds; none before the page said.
  defp page_query(%{page_url: url}) when is_binary(url),
    do: (URI.parse(url).query || "") |> URI.decode_query()

  defp page_query(_ctx), do: %{}

  # The tab the page's address carries (`?pipeline_tab=`, kept there by the
  # `FlowCanvas` hook): the tab opens on it, Tests' run starting from
  # `update/2` as the tab is drawn. A flow opened on an exchange or a
  # revision takes no tab from the page (`load/2`).
  defp page_tab(state, %{"pipeline_tab" => tab}, user)
       when tab in ~w(tests alerts executions history),
       do: FlowState.show_details_tab(state, tab, user)

  defp page_tab(state, _query, _user), do: state

  # The layout the page's address carries (`?pipeline_layout=`, kept there by
  # the `FlowCanvas` hook, as the flow page keeps it), else the user's
  # default (`FlowParallel.wanted_layout/2`): Parallel or Text opens the
  # editor (`FlowParallel.set_layout/3`, which refuses it for an earlier
  # revision); Horizontal or Vertical goes to the hook as the tab's
  # `url_orientation`.
  defp page_layout(state, query, user) do
    case FlowParallel.wanted_layout(query, user) do
      layout when layout in ["parallel", "text"] -> FlowParallel.set_layout(state, layout, user)
      layout when layout in ["horizontal", "vertical"] -> Map.put(state, :url_orientation, layout)
      _none -> state
    end
  end

  # One tab per pipeline, and one per earlier revision of it opened: the
  # exchange it previews is not part of its key.
  @impl AlterneraWeb.Workbench.Item
  def key(%{pipeline: pipeline} = state),
    do: "pipeline-flow:#{pipeline.id}" <> version_suffix(state)

  @impl AlterneraWeb.Workbench.Item
  def storage_key(%{pipeline: pipeline, opened_exchange_id: exchange} = state),
    do:
      FlowComponents.workbench_key(to_string(pipeline.id), exchange,
        revision: earlier_revision(state),
        request_draft: FlowRequestDraft.request_id(state)
      )

  # A new pipeline asked for again with the same seed is the tab already
  # open in that tenant: its Create writes to the tab's tenant, so another's
  # would not do.
  @impl AlterneraWeb.Workbench.Item
  def open_key("new" <> rest = id, tabs, tenant_id)
      when rest == "" or binary_part(rest, 0, 1) == "?" do
    {_document_id, seed} = new_id(id)

    Enum.find_value(tabs, fn tab ->
      if match?("pipeline-flow:new:" <> _uuid, tab.key) and tab.tenant_id == tenant_id and
           tab |> Map.get(:state, %{}) |> Map.get(:seed, %{}) == seed,
         do: tab.key
    end)
  end

  def open_key(id, tabs, _tenant_id) do
    {uuid, _exchange, revision} = split_id(id)
    revision = if is_integer(revision), do: revision
    request_id = if revision, do: nil, else: request_draft(id)
    keys = ["pipeline-flow:" <> uuid <> revision_suffix(revision) <> draft_suffix(request_id)]
    # A revision that is the current one is drawn in the pipeline's tab.
    keys = if revision, do: keys ++ [current_key(uuid, revision, tabs)], else: keys
    Enum.find(keys, fn key -> key && Enum.any?(tabs, &(&1.key == key)) end)
  end

  # The pipeline's own tab, when it shows `revision` as its current one.
  defp current_key(uuid, revision, tabs) do
    key = "pipeline-flow:" <> uuid

    if Enum.any?(tabs, &(&1.key == key and Map.get(&1.state.pipeline, :revision) == revision)),
      do: key
  end

  # The revision a tab draws when it is not the pipeline's saved state;
  # while History draws other revisions, the one the tab was opened at
  # (`FlowHistory.home_revision/1`), so the tab keeps its key.
  defp earlier_revision(state) do
    case FlowHistory.home_revision(state) do
      {:ok, home} -> home
      :none -> drawn_earlier_revision(state)
    end
  end

  defp drawn_earlier_revision(%{revision: %{number: number}} = state) do
    if FlowState.historical?(state), do: number
  end

  defp drawn_earlier_revision(_state), do: nil

  defp version_suffix(state),
    do:
      revision_suffix(earlier_revision(state)) <>
        draft_suffix(FlowRequestDraft.request_id(state))

  defp draft_suffix(request_id) when is_binary(request_id), do: "?request_draft=" <> request_id
  defp draft_suffix(_none), do: ""

  defp revision_suffix(revision) when is_integer(revision), do: "?revision=#{revision}"
  defp revision_suffix(_none), do: ""

  # The open tab asked for again with an exchange: its preview follows it.
  # Asked for by the pen: edit mode, from `update/2`, which has the user.
  @impl AlterneraWeb.Workbench.Item
  def reopen(id, %{state: state}) do
    {_uuid, exchange, _revision} = split_id(id)

    state = if exchange, do: FlowState.open_exchange(state, exchange), else: state
    state = state |> put_compare_asked(id) |> put_step_asked(id)

    cond do
      executions?(id) -> Map.put(state, :tab_asked, "executions")
      history?(id) -> Map.put(state, :tab_asked, "history")
      tests?(id) -> Map.put(state, :tab_asked, "tests")
      edit?(id) -> Map.put(state, :edit_asked?, true)
      true -> state
    end
  end

  @impl AlterneraWeb.Workbench.Item
  def title(%{pipeline: pipeline} = state) do
    case {FlowRequestDraft.of(state), earlier_revision(state)} do
      {%{request: request}, _none} -> "Draft · #{pipeline.name} (#{request.title})"
      {nil, nil} -> "Flow · " <> (pipeline.name || "New pipeline")
      {nil, revision} -> "Flow · #{pipeline.name} (revision #{revision})"
    end
  end

  # The drawn editor's draft (`Editor.SessionBridge.tell_draft/1`): the
  # Workbench settles the other flows' previews after a pause
  # (`sync_called_drafts/2`). One from an editor no longer drawn is
  # dropped: its tab has no draft beside the others.
  @impl AlterneraWeb.Workbench.Item
  def handle_info({:pipeline_editor_draft, draft, outer_ids}, %{state: state}, %{shown?: true}) do
    parallel = %{state.parallel | draft: draft, outer_ids: outer_ids}
    {:ok, %{state | parallel: parallel}, [:called_drafts]}
  end

  def handle_info({:pipeline_editor_draft, _draft, _outer_ids}, %{state: state}, _ctx),
    do: {:ok, state, []}

  # The draft changed in its editing session, which the tab observes
  # while it is shown: drawn again from it once the changes stop coming
  # (`FlowState.schedule_follow/1`). Not drawn, it is read again when
  # shown, so the message is taken and dropped.
  def handle_info({:editing_observed, key}, %{state: state}, ctx) do
    cond do
      key != FlowState.draft_key(state) -> :unhandled
      ctx.shown? -> {:ok, FlowState.schedule_follow(state), []}
      true -> {:ok, state, []}
    end
  end

  # The draft's editing session went down (`Editing.SessionWatch`): the
  # tab joins it again or reads it again (`FlowEditing.session_down/4`),
  # drawn or not, so its own participant is not left in a session that is gone.
  def handle_info(
        {:editing_observed_down, key, {:session_down, pid, reason}},
        %{state: state},
        ctx
      ) do
    if key == FlowState.draft_key(state),
      do: {:ok, FlowEditing.session_down(state, pid, reason, ctx.current_user), []},
      else: :unhandled
  end

  # A pipeline saved, by anyone (the Workbench's tenant topic): a shown
  # tab drawing it, as itself, a wrapper or a callee, reads it again
  # (`FlowState.follow_saved/4`). Not drawn, it is read again when shown.
  # Its open editors read their lists of the other pipelines again
  # (`OtherPipelines`).
  def handle_info({:pipeline_changed, _tenant_id, id, meta} = message, %{state: state}, ctx) do
    tell_editors(state, message, ctx)

    cond do
      to_string(id) not in FlowState.pipeline_ids(state) -> :unhandled
      ctx.shown? -> {:ok, FlowState.follow_saved(state, id, meta, ctx.current_user), []}
      true -> {:ok, state, []}
    end
  end

  # A request's draft saved, taken or discarded: the switcher and the group
  # of its tests, or the draft shown (`FlowState.follow_request_draft/3`).
  # Not drawn, the tab is read again when shown, but closes at once when its
  # draft is gone.
  def handle_info({event, _tenant_id, _id, meta} = message, %{state: state}, ctx)
      when event in [:request_draft_changed, :request_draft_deleted] do
    if ctx.shown? or event == :request_draft_deleted do
      case FlowState.follow_request_draft(state, message, ctx.current_user) do
        {:ok, state} ->
          {:ok, state, []}

        {:pipeline, own} ->
          if ctx.shown?, do: FlowState.observe_draft(own)
          notify = {:notify, :success, FlowRequestDraft.kept_test_message(state, meta)}
          {:ok, own, [{:rekey_if_free, key(own)}, notify]}

        :gone ->
          {:ok, state,
           [:close, {:notify, :success, FlowRequestDraft.closed_message(state, meta)}]}
      end
    else
      {:ok, state, []}
    end
  end

  # The Alerts panel changed a rule or an alert (`AlertsHere`): the marks
  # and the count read again.
  def handle_info({:alerts_here_changed, :pipeline, id}, %{state: state}, ctx) do
    if to_string(state.pipeline.id) == id,
      do: {:ok, FlowAlerts.reload(state, ctx.current_user), []},
      else: :unhandled
  end

  def handle_info({:pipelines_deleted, _tenant_id, _ids, _meta} = message, %{state: state}, ctx) do
    if tell_editors(state, message, ctx), do: {:ok, state, []}, else: :unhandled
  end

  # The tenant's triggers changed: the Triggers sheet reads its own again
  # (`FlowTriggers.refresh/2`).
  def handle_info({:triggers_changed, tenant_id}, %{state: state}, ctx) do
    if to_string(tenant_id) == to_string(state.tenant_id),
      do: {:ok, FlowTriggers.refresh(state, ctx.current_user), []},
      else: :unhandled
  end

  # A new pipeline's draft ended, by someone else or by this tab: looked at
  # again once what is already in the mailbox has run, by when this tab's
  # own Create has re-keyed it (`{:flow_created, state}`) or its Discard
  # closed it, and the message finds no tab. A tab not drawn takes it too.
  def handle_info({:editing_observed_ended, key, info}, %{state: state}, _ctx) do
    if key == FlowState.draft_key(state) do
      send(self(), {:flow_draft_ended, key, info})
      {:ok, state, []}
    else
      :unhandled
    end
  end

  def handle_info({:flow_draft_ended, key, info}, %{state: state}, ctx) do
    cond do
      key != FlowState.draft_key(state) ->
        :unhandled

      is_binary(state.created) ->
        {:ok, state, []}

      true ->
        {state, actions} = FlowParallel.ended(state, info)
        parallel_actions(state, actions, ctx.current_user)
    end
  end

  # Who is in the draft, or what it changed: the canvas's chips and marks.
  def handle_info({:editing_observed_presence, key}, %{state: state}, ctx) do
    cond do
      key != FlowState.draft_key(state) -> :unhandled
      ctx.shown? -> {:ok, FlowState.follow_presence(state), []}
      true -> {:ok, state, []}
    end
  end

  def handle_info({:flow_follow_draft, key}, %{state: state}, ctx) do
    cond do
      key != FlowState.draft_key(state) -> :unhandled
      ctx.shown? -> {:ok, FlowEditing.follow_scheduled(state, ctx.current_user), []}
      true -> {:ok, %{state | follow_timer: nil}, []}
    end
  end

  # The test's editor in the details column (`FlowTestSidebar`).
  def handle_info({:flow_test_editor, session, message}, %{state: state}, ctx),
    do: {:ok, FlowTestEditing.message(state, session, message, ctx.current_user), []}

  # A new pipeline just created (`follow_created/1`): the tab is the
  # created pipeline's from now on.
  def handle_info({:flow_created, state}, _tab, _ctx), do: {:ok, state, [{:rekey, key(state)}]}

  # Who is in the drawn editor's draft (`Editor.SessionBridge.tell_presence/1`),
  # for the title row while the Parallel or Text layout is shown; one that
  # comes after the layout went back to the canvas is the old editor's.
  def handle_info({:pipeline_editor_presence, participants, me}, %{state: state}, _ctx) do
    if FlowParallel.parallel?(state),
      do: {:ok, put_in(state.parallel[:presence], %{participants: participants, me: me}), []},
      else: {:ok, state, []}
  end

  # A definition or an example saved in the tenant (every tab hears it,
  # `WorkbenchLive`): the API section under the canvas and the one in the
  # editor's Details column, whose id carries the tab's pane, read their
  # drift and examples again.
  def handle_info({:api_definitions_changed, tenant_id}, %{key: key, state: state}, ctx) do
    if to_string(tenant_id) == to_string(state.tenant_id) do
      ApiSection.refresh(ApiSection.section_id(Workbench.item_dom_id(key) <> "-flow"))
      FlowSummary.refresh(Workbench.item_dom_id(key) <> "-flow")

      if state.pipeline.id && ctx.pane do
        ApiSection.refresh(
          ApiSection.editor_section_id(Workbench.dom_prefix(ctx.pane), state.pipeline.id)
        )
      end
    end

    {:ok, state, []}
  end

  # The test review the Workbench showed over this pipeline's tab closed
  # (every tab hears it, `WorkbenchLive`): a verdict may have changed the
  # tests, so they are read again and run at the next `take_run/1`, and
  # the one open for editing too when it has nothing unsaved (a save from
  # the old copy is refused as stale).
  def handle_info({:pipeline_test_review_closed, pipeline_id}, %{state: state}, ctx) do
    if to_string(Map.get(state.pipeline || %{}, :id)) == pipeline_id,
      do:
        {:ok,
         state
         |> FlowTests.reread(ctx.current_user)
         |> FlowTestEditing.reread_open(ctx.current_user), []},
      else: {:ok, state, []}
  end

  # A pipeline test's update settled, checked or run anywhere (every tab
  # hears it, `WorkbenchLive`): the Tests tab's counts are read again.
  def handle_info(message, %{state: state}, _ctx)
      when is_tuple(message) and
             elem(message, 0) in [
               :pipeline_test_updates_changed,
               :pipeline_test_staleness_complete,
               :pipeline_test_run
             ],
      do:
        if(FlowTests.concerns?(state, message),
          do: {:ok, FlowTests.refresh_counts(state), []},
          else: {:ok, state, []}
        )

  # The Parallel layout's editor (`FlowParallel`), with this tab's key as
  # its host tag: its messages, as the editor tab takes them.
  def handle_info(message, %{state: state}, ctx) do
    case FlowParallel.message(state, message, ctx.current_user) do
      :unhandled -> :unhandled
      {state, actions} -> parallel_actions(state, actions, ctx.current_user)
    end
  end

  # Whether the message was about the tab's tenant; its editors are told
  # while it is shown.
  defp tell_editors(state, message, ctx) do
    case OtherPipelines.changed_ids(message, state.tenant_id) do
      nil ->
        false

      ids ->
        if ctx.shown?,
          do: OtherPipelines.tell_flow(state, Workbench.item_dom_id(key(state)) <> "-flow", ids)

        true
    end
  end

  defp parallel_actions(state, actions, user) do
    {state, effects} =
      Enum.reduce(actions, {state, []}, fn
        {:forward, message}, {state, effects} ->
          send_update(Editor, id: FlowParallel.editor_id(state), editing_message: message)
          {state, effects}

        :refresh, {state, effects} ->
          {FlowState.refresh(state, user), effects}

        # The editor's Create: the tab is the created pipeline's from now on.
        :created, {state, effects} ->
          created_effects(state, effects, user)

        {:gone, level, message}, {state, effects} ->
          {state, effects ++ [:close, {:notify, notify_level(level), message}]}

        {:preview, choice}, {state, effects} ->
          {FlowState.set_preview_source(state, choice, user), effects}

        {:notify, level, message}, {state, effects} ->
          {state, effects ++ [{:notify, notify_level(level), message}]}
      end)

    {:ok, state, effects}
  end

  defp created_effects(%{created: id} = state, effects, user) do
    case read_created(state, id, user) do
      {:ok, created} ->
        notify = {:notify, :success, FlowParallel.created_message(state)}
        {created, effects ++ [{:rekey, key(created)}, notify]}

      {:error, message} ->
        {%{state | created: nil}, effects ++ [{:notify, :error, message}]}
    end
  end

  defp notify_level(:info), do: :success
  defp notify_level(level), do: level

  # The Parallel editor's editing session: its messages come to this tab.
  @impl AlterneraWeb.Workbench.Item
  def editing_key(%{state: state}),
    do: if(FlowParallel.parallel?(state), do: FlowParallel.editing_key(state))

  # Not drawn any more: the draft's changes are read when it is shown again.
  @impl AlterneraWeb.Workbench.Item
  # The participant it joined to edit is left too (`FlowEditing.leave/1`): the
  # draft stays, and the next change joins again.
  def deactivate(%{state: state}) do
    FlowState.unobserve_draft(state)

    state
    |> FlowEditing.leave()
    |> FlowEditing.stay()
    |> FlowParallel.leave()
    |> FlowTestEditing.stay()
  end

  @doc """
  The flow tabs among `tabs` whose editor's `called_drafts` change, as
  `{key, state}`: for each, the unsaved drafts of the flow tabs in `drawn`
  (the keys drawn in a pane) of its tenant whose editor (Parallel or Text)
  told one, that its preview runs on the way out (`outer_ids`), or that
  its pipeline (as its draft or else as saved) or those wrappers reach
  through their calls, at any depth (`Pipelines.CalledDrafts`). The saved
  pipelines a call finds are read once per tenant, and only when some tab
  has a draft to give. Nothing is stored: the drafts live in this process,
  and the preview stays a dry run. A new pipeline has no id to be called
  by and takes none.
  """
  @spec sync_called_drafts([map()], [String.t()]) :: [{String.t(), map()}]
  def sync_called_drafts(tabs, drawn) do
    mine = Enum.filter(tabs, &(&1.type == __MODULE__ and saved_current?(&1.state)))

    drafts =
      for %{key: key, tenant_id: tenant_id, state: %{parallel: %{draft: %{} = draft}} = state} <-
            mine,
          key in drawn,
          reduce: %{} do
        acc ->
          id = to_string(state.pipeline.id)
          Map.update(acc, tenant_id, %{id => draft}, &Map.put(&1, id, draft))
      end

    saved =
      Map.new(drafts, fn {tenant_id, _drafts} -> {tenant_id, CallTargets.pipelines(tenant_id)} end)

    for %{key: key, tenant_id: tenant_id, state: state} <- mine,
        called = called_drafts(state, Map.get(drafts, tenant_id, %{}), Map.get(saved, tenant_id)),
        called != state.parallel.called_drafts,
        do: {key, put_in(state.parallel.called_drafts, called)}
  end

  @doc """
  The unsaved draft (`%{name, pipeline}`) the editor of the flow tab
  `tab` last told, while the tab is a saved pipeline's as it is now; nil
  otherwise (`PipelineTestEditorItem.sync_owner_drafts/2`).
  """
  @spec draft(map()) :: map() | nil
  def draft(%{type: __MODULE__, state: state}) do
    if saved_current?(state), do: state.parallel.draft
  end

  def draft(_tab), do: nil

  # A saved pipeline as it is now: not a new one, nor an earlier revision,
  # nor a request's draft, which no other flow's preview runs.
  defp saved_current?(state),
    do:
      not FlowState.new?(state) and is_nil(earlier_revision(state)) and
        not FlowRequestDraft.draft?(state)

  # Each as `%{name, pipeline, role}`: `:wrapper` for a pipeline the
  # preview runs on the way out (`outer_ids`, what `PreviewInputs` read off
  # the recorded exchange), `:call` for one reached through the calls of
  # the tab's pipeline or of those wrappers (as their drafts or as saved).
  defp called_drafts(state, drafts, saved) when map_size(drafts) > 0 do
    id = to_string(state.pipeline.id)
    %{draft: draft, outer_ids: outer_ids} = state.parallel
    caller = if draft, do: draft.pipeline, else: state.pipeline
    pipelines = Map.new(drafts, fn {draft_id, draft} -> {draft_id, draft.pipeline} end)
    wrapper_ids = Enum.reject(outer_ids, &(&1 == id))

    wrappers =
      for wrapper_id <- wrapper_ids, Map.has_key?(drafts, wrapper_id), into: %{} do
        {wrapper_id, Map.put(Map.fetch!(drafts, wrapper_id), :role, :wrapper)}
      end

    wrapper_pipelines =
      for wrapper_id <- wrapper_ids,
          pipeline = Map.get(pipelines, wrapper_id) || saved_pipeline(saved, wrapper_id),
          do: pipeline

    calls =
      for caller <- [caller | wrapper_pipelines],
          call_id <- CalledDrafts.reachable(caller, pipelines, saved),
          call_id != id and not Map.has_key?(wrappers, call_id),
          into: %{} do
        {call_id, Map.put(Map.fetch!(drafts, call_id), :role, :call)}
      end

    Map.merge(calls, wrappers)
  end

  defp called_drafts(_state, _drafts, _saved), do: %{}

  defp saved_pipeline(saved, id), do: Enum.find(saved, &(to_string(Map.get(&1, :id)) == id))

  # A test with unsaved changes asks first, in the footer; a pipeline being
  # edited with unsaved changes in the footer, as the editor's tab does.
  @impl AlterneraWeb.Workbench.Item
  def request_close(%{state: state}) do
    case FlowTestEditing.request_close(state) do
      :close -> FlowEditing.request_close(state)
      ask -> ask
    end
  end

  # In every layout: on the canvas no editor is in the session (`editing_key/1`).
  @impl AlterneraWeb.Workbench.Item
  def new_draft_key(%{state: state}),
    do: if(FlowState.new?(state), do: FlowState.draft_key(state))

  # A saved pipeline's draft waits for the next opening. A new one's goes ten
  # minutes after its last participant left (`Editing.Session`), and a test
  # edited on the flow is the tab's alone.
  @impl AlterneraWeb.Workbench.Item
  def keeps_draft?(%{state: state}),
    do: not FlowState.new?(state) and not FlowTestEditing.dirty?(state)

  @impl AlterneraWeb.Workbench.Item
  def closing?(state), do: state.close_warning or FlowTestEditing.closing_tab?(state)

  attr :state, :map, required: true
  attr :target, :string, required: true

  @impl AlterneraWeb.Workbench.Item
  # Called by the Workbench with a plain map, not through HEEx, so it
  # cannot `assign/3`.
  def actions(assigns) do
    ~H"""
    <FlowComponents.close_question
      :if={@state.close_warning}
      id={Workbench.item_dom_id(key(@state)) <> "-flow"}
      state={@state}
      target={@target}
    />
    <FlowComponents.edit_actions
      :if={not @state.close_warning}
      id={Workbench.item_dom_id(key(@state)) <> "-flow"}
      state={@state}
      target={@target}
      dom_prefix={Workbench.dom_prefix(Map.get(assigns, :pane, 0))}
    />
    """
  end

  @impl AlterneraWeb.Workbench.Item
  # Called like `actions/1`.
  def title_center(assigns) do
    ~H"""
    <FlowComponents.frame_presence
      id={Workbench.item_dom_id(key(@state)) <> "-flow"}
      state={@state}
    />
    """
  end

  @impl AlterneraWeb.Workbench.Item
  def title_center?(state), do: FlowComponents.frame_presence?(state)

  # ---- Component -----------------------------------------------------------

  @impl Phoenix.LiveComponent
  # A step's configuration saved from the details (`FlowStepEditor`): the
  # flow is read again, keeping what was picked.
  # What a request for an open tab may ask of it (`reopen/2`), done by
  # `take_asks/2` once the tab is drawn.
  @asks [:tab_asked, :edit_asked?, :compare_asked, :step_asked]

  def update(%{flow_step_saved: true}, socket) do
    {:ok, put_state(socket, FlowState.refresh(socket.assigns.state, socket.assigns.current_user))}
  end

  # Only the selected tab is drawn, so a first update is the tab shown
  # (again): the user may have changed the draft in the editor meanwhile.
  # A tab just opened was read a moment ago (`load/2`, `fresh?`): it is
  # not read again.
  def update(assigns, socket) do
    %{tab: tab} = assigns
    first? = not Map.has_key?(socket.assigns, :key)

    socket =
      socket
      |> assign(:key, tab.key)
      |> assign(:state, tab.state)
      |> assign(:current_user, assigns.current_user)
      |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))
      |> assign(:presence_in_frame?, Map.get(assigns, :in_frame?, false))

    # What a request for the tab asked of it (`reopen/2`) is set aside
    # first: a tab shown again (a Workbench restored after a minimise)
    # reads itself again below, and that read keeps none of it.
    {asks, state} = Map.split(tab.state, @asks)

    # A flow switched to another exchange (`reopen/2`) reads its Preview
    # again. A tab shown (again) reads itself again: the pipeline may have
    # been saved, or its draft changed, in the editor's tab meanwhile.
    fresh = FlowState.ensure_preview(state, assigns.current_user)
    # A test run started before the tab was last switched away from
    # never reported back: it runs again.
    fresh =
      if first? do
        fresh
        |> FlowTests.resume()
        |> FlowTests.reread(assigns.current_user)
        |> FlowTestEditing.reread_open(assigns.current_user)
        |> FlowState.resume_dry_run()
      else
        fresh
      end

    fresh =
      if first? do
        # The draft's changes while the tab is shown (`handle_info/3`),
        # observed before it is read again.
        FlowState.observe_draft(fresh)

        case {Map.get(fresh, :fresh?), FlowState.ended_draft(fresh)} do
          {true, _ended} ->
            Map.delete(fresh, :fresh?)

          # Its draft ended while it was not drawn: nothing to join or read.
          {_shown_again, {:ok, info}} ->
            send(self(), {:flow_draft_ended, FlowState.draft_key(fresh), info})
            fresh

          _shown_again ->
            fresh
            |> FlowEditing.rejoin(assigns.current_user)
            |> FlowState.refresh(assigns.current_user)
        end
      else
        fresh
      end

    fresh = take_asks(Map.merge(fresh, asks), assigns.current_user)

    socket = if fresh == tab.state, do: socket, else: put_state(socket, fresh)
    {:ok, run_background(socket)}
  end

  # What a request for an open tab asked of it (`reopen/2`), done now that
  # it is drawn: a tab, edit mode, two revisions compared, a step shown.
  defp take_asks(state, user) do
    state =
      case Map.pop(state, :tab_asked) do
        {nil, state} -> state
        {tab, state} -> FlowTestEditing.show_tab(state, tab, user)
      end

    state =
      case Map.pop(state, :edit_asked?) do
        {true, state} -> FlowEditing.open_to_edit(state, user)
        {_none, state} -> state
      end

    state =
      case Map.pop(state, :compare_asked) do
        {[a, b], state} -> compare_revisions(state, a, b, user)
        {_none, state} -> state
      end

    case Map.pop(state, :step_asked) do
      {nil, state} -> state
      {step, state} -> FlowParallel.show_step(state, step, user)
    end
  end

  # History, the two revisions ticked; a revision already ticked stays so.
  defp compare_revisions(state, a, b, user) do
    state = FlowState.show_details_tab(state, "history", user)

    case state do
      %{history: %{compare: compare}} ->
        Enum.reduce([a, b], state, fn revision, acc ->
          if revision in compare, do: acc, else: FlowHistory.toggle_compare(acc, revision, user)
        end)

      _no_history ->
        Logger.warning(
          "[Workbench.PipelineFlowItem] History did not open to compare revisions #{a} and #{b}"
        )

        state
    end
  end

  # The tests' run, when one is due (`FlowTests.take_run/1`): the flow
  # just opened, or the drawn pipeline changed, on any tab (a draft change
  # comes as a new state from the Workbench, through `update/2`).
  # (and the Preview's dry run, `FlowState.take_dry_run/2`, the same way).
  defp run_background(socket) do
    user = socket.assigns.current_user
    {state, dry_run} = FlowState.take_dry_run(socket.assigns.state, user)
    {state, tests} = FlowTests.take_run(state)
    {state, run} = FlowRuns.take(state, user)
    {state, jobs} = FlowTestActions.take(state, user)
    {state, replay} = FlowExecutions.take_replay(state)

    if replay,
      do: send(self(), {:workbench_open, ReplayItem.key_for(replay), state.tenant_id})

    if dry_run || tests || run || jobs != [] || replay do
      socket
      |> put_state(state)
      |> then(&if(dry_run, do: start_async(&1, :flow_dry_run, dry_run), else: &1))
      |> then(&if(tests, do: start_async(&1, :flow_tests, tests), else: &1))
      |> then(&if(run, do: start_async(&1, :flow_run_step, run), else: &1))
      |> then(
        &Enum.reduce(jobs, &1, fn {name, fun}, socket -> start_async(socket, name, fun) end)
      )
    else
      socket
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async(:flow_tests, result, socket),
    do: {:noreply, put_state(socket, FlowTests.ran(socket.assigns.state, result))}

  def handle_async(:flow_dry_run, result, socket),
    do: {:noreply, put_state(socket, FlowState.dry_ran(socket.assigns.state, result))}

  # A stored test run or a staleness check (`FlowTestActions`).
  def handle_async(name, result, socket)
      when name in [:flow_tests_saved, :flow_tests_staleness] do
    state = FlowTestActions.done(socket.assigns.state, name, result, socket.assigns.current_user)
    {:noreply, put_state(socket, state)}
  end

  # A step's call (`FlowRuns`): its output read again, the dry run started.
  def handle_async(:flow_run_step, result, socket) do
    state = FlowRuns.ran(socket.assigns.state, result, socket.assigns.current_user)
    {:noreply, socket |> put_state(state) |> run_background()}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={Workbench.item_dom_id(@key)} data-workbench-item={@key} class="space-y-3">
      <.callout :if={not @state.pipeline.enabled} kind={:info} size={:sm}>
        This pipeline is disabled: no request runs it.
      </.callout>
      <.callout :if={@state.deleted?} kind={:warning} size={:sm}>
        This pipeline was deleted. The flow shows it as it was.
      </.callout>
      <.callout
        :if={@state.seed_notice}
        id={Workbench.item_dom_id(@key) <> "-seed-notice"}
        kind={:warning}
        size={:sm}
      >
        {@state.seed_notice}
      </.callout>
      <.revision_callout
        id={Workbench.item_dom_id(@key) <> "-revision"}
        revision={FlowExecutionMode.callout_revision(@state)}
        pipeline_id={@state.pipeline.id}
        current_user={@current_user}
        size={:sm}
        class={nil}
      />
      <.flow_view
        id={Workbench.item_dom_id(@key) <> "-flow"}
        state={@state}
        target={@myself}
        current_user={@current_user}
        host_tag={@key}
        dom_prefix={@dom_prefix}
        sync_url="browser"
        url_orientation={Map.get(@state, :url_orientation)}
        presence_in_frame?={@presence_in_frame?}
      />
    </div>
    """
  end

  @impl Phoenix.LiveComponent
  # The Summary's Settings card (`FlowSummary`), which may change the tab.
  def handle_event("select_node", %{"path" => "pipeline"}, socket) do
    state = FlowTestEditing.open_settings(socket.assigns.state, socket.assigns.current_user)
    {:noreply, socket |> put_state(state) |> run_background()}
  end

  # A step selected As recorded starts the dry run for its editor's
  # template values (`FlowState.take_dry_run/2`).
  def handle_event("select_node", %{"path" => path}, socket) do
    state = FlowState.select(socket.assigns.state, path, socket.assigns.current_user)
    {:noreply, socket |> put_state(state) |> run_background()}
  end

  def handle_event("close_node", _params, socket) do
    {:noreply,
     socket
     |> put_state(FlowState.deselect(socket.assigns.state))
     |> push_event("flow-deselect", %{})}
  end

  def handle_event("details_tab", %{"tab" => tab}, socket) do
    state = FlowTestEditing.show_tab(socket.assigns.state, tab, socket.assigns.current_user)
    {:noreply, socket |> put_state(state) |> run_background()}
  end

  # The "Preview against" selector and the last match's refresh.
  def handle_event("set_preview_source", %{"source" => source}, socket) do
    %{state: state, current_user: user} = socket.assigns
    {:noreply, put_state(socket, FlowState.set_preview_source(state, source, user))}
  end

  def handle_event("refresh_last_match", _params, socket) do
    %{state: state, current_user: user} = socket.assigns
    {:noreply, put_state(socket, FlowState.refresh_last_match(state, user))}
  end

  def handle_event("toggle_calls", _params, socket) do
    {:noreply,
     socket
     |> put_state(FlowState.toggle_calls(socket.assigns.state))
     |> push_event("flow-refit", %{})}
  end

  def handle_event("toggle_call", %{"path" => path}, socket) do
    {:noreply,
     socket
     |> put_state(FlowState.toggle_call(socket.assigns.state, path))
     |> push_event("flow-refit", %{})}
  end

  def handle_event("toggle_wrappers", _params, socket) do
    {:noreply,
     socket
     |> put_state(FlowState.toggle_wrappers(socket.assigns.state))
     |> push_event("flow-refit", %{})}
  end

  def handle_event("show_wrapper", %{"id" => id}, socket) when is_binary(id) do
    {:noreply,
     socket
     |> put_state(FlowState.show_wrapper(socket.assigns.state, id))
     |> push_event("flow-refit", %{})}
  end

  def handle_event("hide_wrapper", %{"id" => id}, socket) when is_binary(id) do
    {:noreply,
     socket
     |> put_state(FlowState.hide_wrapper(socket.assigns.state, id))
     |> push_event("flow-refit", %{})}
  end

  # Discard and close, asked by the tab's closing: it closes.
  def handle_event("flow_test_edit_discard", params, socket) do
    if FlowTestEditing.closing_tab?(socket.assigns.state) do
      send(self(), {:workbench_close, socket.assigns.key})
      {:noreply, socket}
    else
      flow_event("flow_test_edit_discard", params, socket)
    end
  end

  # The closing question's answers (`FlowEditing.request_close/1`).
  def handle_event("flow_close_keep", _params, socket) do
    send(self(), {:workbench_close, socket.assigns.key})
    {:noreply, socket}
  end

  def handle_event("flow_close_discard", _params, socket) do
    %{state: state, current_user: user} = socket.assigns
    {:noreply, close_unless_refused(socket, FlowEditing.discard(state, user))}
  end

  def handle_event("flow_close_save", _params, socket) do
    %{state: state, current_user: user} = socket.assigns
    {:noreply, close_unless_refused(socket, FlowEditing.save(state, user))}
  end

  def handle_event(event, params, socket) do
    if event in FlowEvents.events() do
      flow_event(event, params, socket)
    else
      ignore(event, params, socket)
    end
  end

  defp flow_event(event, params, socket) do
    %{state: state, current_user: user} = socket.assigns

    {:noreply,
     socket
     |> put_state(FlowEvents.handle(event, params, state, user))
     |> follow_created()
     |> run_background()}
  end

  # A refused save or discard stays open, saying why in the status line.
  defp close_unless_refused(socket, %{edit_notice: {:error, _message}} = state),
    do: put_state(socket, FlowEditing.stay(state))

  # Save asks about the pipelines a renamed input reaches first
  # (`RenameWizard`): the tab stays open on the question.
  defp close_unless_refused(socket, %{rename_wizard: %{}} = state),
    do: put_state(socket, FlowEditing.stay(state))

  defp close_unless_refused(socket, state) do
    send(self(), {:workbench_close, socket.assigns.key})
    put_state(socket, state)
  end

  defp ignore(event, params, socket) do
    Logger.warning(
      "[#{@log}] Ignoring #{inspect(event)} (#{inspect(params)}): the Workbench's flow " <>
        "does not offer it"
    )

    {:noreply, socket}
  end

  # A new pipeline just created: the created pipeline is read and the tab
  # re-keyed to it, through the Workbench (`handle_info/3`).
  defp follow_created(%{assigns: %{state: %{created: id} = state, current_user: user}} = socket)
       when is_binary(id) do
    case read_created(state, id, user) do
      {:ok, created} ->
        created = %{created | edit_notice: {:info, FlowParallel.created_message(state)}}
        send(self(), {:workbench_item, socket.assigns.key, {:flow_created, created}})
        socket

      {:error, message} ->
        put_state(socket, %{state | created: nil, edit_notice: {:error, message}})
    end
  end

  defp follow_created(socket), do: socket

  # The created pipeline's flow, in the layout it was created in: on the
  # canvas in edit mode, as the flow page opens it.
  defp read_created(state, id, user) do
    case FlowState.read(id, user, state.tenant_id) do
      {:ok, created} ->
        {:ok,
         created
         |> FlowParallel.carry_over(state, user)
         |> FlowEditing.settle(user)
         |> Map.merge(Map.take(state, [:url_orientation]))}

      {:error, error} ->
        Logger.error("[#{@log}] The created pipeline #{id} could not be read: #{inspect(error)}")
        {:error, "Created, but it could not be read."}
    end
  end

  # The component's state is the tab's: the Workbench keeps it, so a tab
  # switched away and back shows what was picked.
  defp put_state(socket, state) do
    send(self(), {:workbench_item_state, socket.assigns.key, state})
    assign(socket, :state, state)
  end
end
