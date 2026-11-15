defmodule AlterneraProxyWeb.Workbench.PipelineEditorItem do
  @moduledoc """
  The pipeline editor (`AlterneraProxyWeb.PipelinesLive.Editor`) as a
  Workbench item (`AlterneraProxyWeb.Workbench.Item`): what the Pipelines
  page's editor modal shows, in a tab.

  ## Keys

    * `"pipeline:<pipeline id>"`: a saved pipeline, read as the user in the
      tab's tenant (`PipelineEditorHost.load_pipeline/3`), read-only for a
      member who may not write pipelines. The request may carry the
      preview's exchange, its choice and a step to bring into view as a
      query (`"pipeline:<id>?exchange=<exchange id>"`, `edit_key/2`); the
      tab's key is `"pipeline:<id>"` all the same. One tab per pipeline:
      asking for an open pipeline with another exchange selects its tab and
      switches its preview to that exchange (`reopen/2`); the draft is
      untouched.
    * `"pipeline:new"`, with the seed as a query
      (`"pipeline:new?from_exchange=<id>"`, `new_key/1`): a pipeline not
      saved yet, blank or seeded from a recorded exchange
      (`PipelineEditorHost.new_pipeline/3`). Creating needs the right to
      write pipelines, read when the tab opens. The tab opens as
      `"pipeline:new:<uuid>"`: its draft is the editing session of the
      document `"new:<uuid>"`, which the editor joins each time it is
      drawn. A second request with the same seed selects that tab.
    * A reload restores a saved pipeline's tab with its preview's exchange
      and choice (`storage_key/1`), and `"pipeline:new:<uuid>"` while its
      draft row is there (a new pipeline's session keeps it until ten
      minutes after its last client left, `Editing.Session`); after that
      the tab is dropped, and the Workbench logs why.

  The title is the editor's: "Edit · <name>" (or "View · <name>" for a
  member who may not write pipelines), "New pipeline".

  ## Hosting the editor

  The editor's messages to its LiveView process (the Workbench's) come here
  through `handle_info/3` and `PipelineEditorHost.message/2`. The editor
  names this tab in each (its `host_tag`, `{:workbench_item, key, message}`),
  and its editing session is this tab's (`editing_key/1`), so with several panes
  drawn the messages reach this tab and no other:

    * the editing session it joined is kept in the tab's state and left
      when the tab stops being drawn (`deactivate/1`: another tab selected,
      this one closed, the Workbench minimised or cleared); the draft stays
      and the editor joins again when the tab comes back;
    * the session's own messages are handed to the editor while it is
      drawn;
    * Save keeps the tab and retitles it, its warnings above Save; a new
      pipeline saved and kept open becomes `"pipeline:<id>"` in place; Save
      and close, Discard and close and Close and keep the draft close it;
    * the preview selector's choice is kept in the tab, so the editor drawn
      again (and a reload) previews the same.

  Close, the tab's ×, Escape and the backdrop on a draft with unsaved
  changes ask first (`request_close/1`, `PipelineEditorHost.request_close/2`):
  the footer shows the editor's own question, and the tab stays open until
  an answer that closes. Switching to another tab asks nothing.

  ## A called pipeline's or a wrapper's draft

  A caller and the pipeline it calls, or an endpoint and a wrapper around
  it, open side by side preview together: the drawn editor tells its tab
  its draft and the pipelines its preview runs on the way out
  (`{:pipeline_editor_draft, draft, outer_ids}`, the draft nil while
  nothing is unsaved), and each change asks the Workbench to settle, after
  a pause (`:called_drafts`), which drafts each pipeline tab's preview runs
  in place of saved pipelines (`sync_called_drafts/2`,
  `Pipelines.CalledDrafts`): the drafts of the drawn pipeline tabs of the
  same tenant that are among its way-out pipelines, or that it or those
  reach through their calls, at any depth. Its editor gets them as `called_drafts` and runs
  its preview again when they change. A tab that stops being drawn
  (closed, another selected, minimised) has no draft to give, so the
  callers beside it go back to the saved pipeline. Nothing is stored: the
  drafts live in this process, and the preview stays a dry run.

  A Call step's Edit, a wrapper's or an inner pipeline's Edit and the
  preview's way in and way out rows open that pipeline as a tab after this
  one (`data-workbench-open`). Links to other pages (Search, the tenant's
  settings) move the page behind and minimise the Workbench, as every live
  link in it does. The version history stays inside the editor.
  """

  use AlterneraProxyWeb, :live_component

  @behaviour AlterneraProxyWeb.Workbench.Item

  require Logger

  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.CalledDrafts
  alias AlterneraProxy.Pipelines.CallTargets
  alias AlterneraProxyWeb.Live.Shared.ModalEditorNav
  alias AlterneraProxyWeb.Live.Shared.PipelineEditorHost
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.OtherPipelines
  alias AlterneraProxyWeb.PipelineWriteAccess
  alias AlterneraProxyWeb.Workbench

  @log "Workbench.PipelineEditorItem"

  # What a saved pipeline's request may carry beside its id: the preview's
  # exchange (`exchange`) and choice (`preview`), and a step to bring into
  # view (`step`). And what a new pipeline's may carry: its seed.
  @edit_params ["exchange", "preview", "step"]
  @seed_params ["from_exchange", "from_operation"]

  @preview_choices ["opened", "source", "last"]

  # ---- Keys ------------------------------------------------------------------

  @doc """
  The key that opens the saved pipeline `id` with what `params` say beside
  it (`"exchange"`, `"preview"`, `"step"`; anything else is left out).
  """
  @spec edit_key(String.t(), map()) :: String.t()
  def edit_key(id, params), do: "pipeline:" <> id <> query(take(params, @edit_params))

  @doc """
  The key that opens a new pipeline seeded as `params` say
  (`"from_exchange"`, or `"from_operation"`, an API definition's operation
  as `ApiDefinitions.PipelineSeed.seed_value/2` writes it; anything else
  is left out).
  """
  @spec new_key(map()) :: String.t()
  def new_key(params), do: "pipeline:new" <> query(take(params, @seed_params))

  defp take(params, names) do
    params
    |> Map.take(names)
    |> Map.reject(fn {_name, value} -> value in [nil, ""] end)
    |> Map.new(fn {name, value} -> {name, to_string(value)} end)
  end

  defp query(params) when params == %{}, do: ""
  defp query(params), do: "?" <> URI.encode_query(params)

  # A saved pipeline's id and the query after it.
  defp split_id(id) do
    case String.split(id, "?", parts: 2) do
      [uuid, query] -> {uuid, take(URI.decode_query(query), @edit_params)}
      [uuid] -> {uuid, %{}}
    end
  end

  # ---- Item ------------------------------------------------------------------

  @impl Workbench.Item
  def type, do: "pipeline"

  # An editor opens where the work grows: its frame is pinned from the
  # first tab (`Tabs`).
  @impl Workbench.Item
  def pins_frame?, do: true

  # Its sticky heading names it: the frame shows no title of its own.
  @impl Workbench.Item
  def own_heading?, do: true

  # The editing session the editor joins: the pipeline's, or a new
  # pipeline's draft.
  @impl Workbench.Item
  def editing_key(%{tenant_id: tenant_id, state: state}),
    do: Sessions.key(tenant_id, :pipeline, document_id(state))

  defp document_id(%{pipeline: %{id: id}}) when is_binary(id), do: id
  defp document_id(%{new_document_id: document_id}), do: document_id

  @impl Workbench.Item
  def valid_id?("new"), do: true
  def valid_id?("new?" <> _query), do: true
  def valid_id?("new:" <> uuid), do: uuid?(uuid)
  def valid_id?(id), do: id |> split_id() |> elem(0) |> uuid?()

  defp uuid?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl Workbench.Item
  def load("new:" <> _uuid = document_id, ctx), do: restore_new(document_id, ctx)
  def load("new", ctx), do: load_new(%{}, ctx)
  def load("new?" <> query, ctx), do: load_new(take(URI.decode_query(query), @seed_params), ctx)

  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    {uuid, params} = split_id(id)

    case PipelineEditorHost.load_pipeline(uuid, user, tenant_id) do
      {:ok, pipeline} ->
        access = PipelineWriteAccess.check(user, tenant_id)
        {:ok, state(pipeline, access, nil, nil, nil) |> put_request(params)}

      {:error, error} ->
        {:error, "not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  # A pipeline not saved yet: refused before it opens, so nobody fills in a
  # form the save then refuses.
  defp load_new(seed, %{current_user: user, tenant_id: tenant_id}) do
    with :ok <- may_create(user, tenant_id) do
      {pipeline, notice} = PipelineEditorHost.new_pipeline(seed, user, tenant_id, &log/2)
      {:ok, state(pipeline, :granted, "new:" <> Ecto.UUID.generate(), seed, notice)}
    end
  end

  # A new pipeline's tab after a reload: its draft, while it is there. The
  # editor opens on a blank pipeline and shows the draft it joins.
  defp restore_new(document_id, %{current_user: user, tenant_id: tenant_id}) do
    with :ok <- may_create(user, tenant_id),
         {:ok, %{}} <- Sessions.draft(Sessions.key(tenant_id, :pipeline, document_id)) do
      pipeline = PipelineEditorHost.blank_pipeline(tenant_id)
      {:ok, state(pipeline, :granted, document_id, nil, nil)}
    else
      {:ok, nil} -> {:error, "its draft is gone"}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, error} -> {:error, "its draft could not be read (#{inspect(error)})"}
    end
  end

  defp log(level, message), do: Logger.log(level, "[#{@log}] " <> message)

  defp may_create(user, tenant_id) do
    case PipelineWriteAccess.check(user, tenant_id) do
      :granted ->
        :ok

      access ->
        PipelineWriteAccess.log_refusal("#{@log} new pipeline", user, tenant_id, access)
        {:error, "the user may not create pipelines (#{access})"}
    end
  end

  # The tab's state: the pipeline the editor opens on (passed back unchanged
  # on every render: a new struct would reset the editor's unsaved edits),
  # the user's write access in the tab's tenant, a new pipeline's draft
  # document and seed, what the seed could not give (`notice`), the
  # preview's exchange (`exchange_id`) and choice, a step to bring into view
  # (`reveal_step`, `{id, ref}`), the host's view of the editor
  # (`PipelineEditorHost.state/0`), the editing session the drawn editor
  # joined, the draft it last told (`draft`, `%{name, pipeline}` or nil),
  # the pipelines its preview runs on the way out (`outer_ids`, as the
  # editor told them) and the drafts its preview runs in place of saved
  # pipelines (`called_drafts`, `sync_called_drafts/2`).
  defp state(pipeline, access, new_document_id, seed, notice) do
    %{
      pipeline: pipeline,
      write_access: access,
      new_document_id: new_document_id,
      seed: seed,
      notice: notice,
      exchange_id: nil,
      preview_choice: nil,
      reveal_step: nil,
      host: PipelineEditorHost.new_state(),
      session: nil,
      draft: nil,
      outer_ids: [],
      called_drafts: %{}
    }
  end

  # What a request for a saved pipeline carries beside its id. Another
  # exchange than the tab previews takes the preview to it (the choice goes
  # back to the editor's default for an opened exchange); a step is brought
  # into view once, on its own ref.
  defp put_request(state, params) do
    state =
      case params["exchange"] do
        nil -> state
        same when same == state.exchange_id -> state
        exchange_id -> %{state | exchange_id: exchange_id, preview_choice: nil}
      end

    state =
      case params["preview"] do
        choice when choice in @preview_choices -> %{state | preview_choice: choice}
        _none -> state
      end

    case params["step"] do
      step when is_binary(step) ->
        if Regex.match?(~r/\A[\w:.\-]{1,80}\z/, step) do
          %{state | reveal_step: {step, System.unique_integer([:positive])}}
        else
          Logger.warning("[#{@log}] Ignoring step=#{inspect(step)}: not a step id")
          state
        end

      nil ->
        state
    end
  end

  @impl Workbench.Item
  def key(%{pipeline: %{id: id}}) when is_binary(id), do: "pipeline:" <> id
  def key(%{new_document_id: document_id}), do: "pipeline:" <> document_id

  # What a reload asks for again: a saved pipeline's key with its preview's
  # exchange and choice, so the tab comes back previewing the same.
  @impl Workbench.Item
  def storage_key(%{pipeline: %{id: id}} = state) when is_binary(id) do
    edit_key(id, %{"exchange" => state.exchange_id, "preview" => state.preview_choice})
  end

  def storage_key(state), do: key(state)

  # A new pipeline asked for again with the same seed is the tab already
  # open; a saved one asked for with an exchange (or a step) is its tab.
  @impl Workbench.Item
  def open_key("new" <> _ = id, tabs) do
    seed =
      case id do
        "new?" <> query -> take(URI.decode_query(query), @seed_params)
        _new -> %{}
      end

    Enum.find_value(tabs, fn
      %{type: __MODULE__, key: key, state: %{seed: ^seed, new_document_id: "new:" <> _}} -> key
      _other -> nil
    end)
  end

  def open_key(id, tabs) do
    {uuid, _params} = split_id(id)
    key = "pipeline:" <> uuid
    if Enum.any?(tabs, &(&1.key == key)), do: key
  end

  # The open tab asked for again: the preview follows the request's
  # exchange, and a step it names comes into view. The draft stays.
  @impl Workbench.Item
  def reopen("new" <> _id, %{state: state}), do: state

  def reopen(id, %{state: state}) do
    {_uuid, params} = split_id(id)
    put_request(state, params)
  end

  @impl Workbench.Item
  def title(%{pipeline: pipeline} = state),
    do: PipelineEditorHost.title(pipeline, can_write?(state))

  defp can_write?(state), do: state.write_access == :granted

  @impl Workbench.Item
  def request_close(%{state: state}) do
    case PipelineEditorHost.request_close(state.host, can_write?(state)) do
      {:ask, host} -> {:ask, %{state | host: host}}
      :close -> :close
    end
  end

  @impl Workbench.Item
  def closing?(state), do: state.host.close_warning

  # The tab is no longer drawn: the editor is gone, so its editing session
  # is left (the draft stays), and a question it was asking goes with it.
  @impl Workbench.Item
  # Its draft is no longer one beside the others either (`sync_called_drafts/2`).
  def deactivate(%{state: state}) do
    if state.session, do: ModalEditorNav.leave(state.session)
    %{state | session: nil, host: PipelineEditorHost.stay(state.host), draft: nil}
  end

  # Keep editing, from this tab's footer (`handle_event/3`): the question
  # goes. It comes through here, not as a state the component sends, so it
  # cannot overwrite what the editor's messages put in the tab meanwhile.
  # The drawn editor's draft (`Editor.SessionBridge.tell_draft/1`): the Workbench
  # settles the callers' previews after a pause. One from an editor no
  # longer drawn is dropped: its tab has no draft beside the others.
  @impl Workbench.Item
  def handle_info({:pipeline_editor_draft, draft, outer_ids}, %{state: state}, %{shown?: true}),
    do: {:ok, %{state | draft: draft, outer_ids: outer_ids}, [:called_drafts]}

  def handle_info({:pipeline_editor_draft, _draft, _outer_ids}, %{state: state}, _ctx),
    do: {:ok, state, []}

  def handle_info({:pipeline_editor_stay, key}, %{key: key, state: state}, _ctx),
    do: {:ok, %{state | host: PipelineEditorHost.stay(state.host)}, []}

  def handle_info({:pipeline_editor_stay, _other_key}, _tab, _ctx), do: :unhandled

  # Another pipeline of the tab's tenant saved or deleted (the Workbench's
  # tenant topic, offered to every tab): the drawn editor reads its lists
  # of the other pipelines again (`OtherPipelines`).
  def handle_info({event, _tenant_id, _id_or_ids, _meta} = message, %{state: state} = tab, ctx)
      when event in [:pipeline_changed, :pipelines_deleted] do
    case OtherPipelines.changed_ids(message, tab.tenant_id) do
      nil ->
        :unhandled

      ids ->
        if ctx.shown?, do: OtherPipelines.tell(Editor, editor_id(state), ids)
        {:ok, state, []}
    end
  end

  # The version history names the pipeline it restored: another editor's.
  def handle_info({tag, resource_id}, %{state: state}, _ctx)
      when tag in [:version_restored, :version_restore_failed, :version_restore_refused] and
             resource_id != state.pipeline.id,
      do: :unhandled

  def handle_info(message, %{state: state} = tab, ctx) do
    case PipelineEditorHost.message(message, state.host) do
      :unhandled ->
        :unhandled

      {effect, host} ->
        {state, effects} = effect(effect, %{state | host: host}, tab, ctx)
        {:ok, state, effects}
    end
  end

  # One of `PipelineEditorHost`'s effects as the tab's next state and what
  # the Workbench does with the tab (`Item.effect/0`).
  defp effect(:none, state, _tab, _ctx), do: {state, []}

  # The editing session the drawn editor joined. A report from an editor
  # that is no longer drawn (it joined just before the tab was left) leaves
  # at once.
  defp effect({:session, editor_id, pid, client_id}, state, _tab, ctx) do
    session = %{editor_id: editor_id, pid: pid, client_id: client_id}

    if ctx.shown? and editor_id == editor_id(state) do
      case state.session do
        %{pid: previous} = old when previous != pid -> ModalEditorNav.leave(old)
        _same_or_none -> :ok
      end

      {%{state | session: session}, []}
    else
      ModalEditorNav.leave(session)
      {state, []}
    end
  end

  # The editing session sends to this process; the drawn editor is the one
  # it is about.
  defp effect({:forward, _key, message}, state, _tab, ctx) do
    if ctx.shown?, do: send_update(Editor, id: editor_id(state), editing_message: message)
    {state, []}
  end

  defp effect({:kept_open, pipeline}, state, _tab, _ctx) do
    {%{state | pipeline: pipeline},
     [{:notify, :success, PipelineEditorHost.saved_message(:updated, pipeline.tenant_id)}]}
  end

  # A new pipeline created and kept open: the tab is the saved pipeline's
  # now, in place, and its editor joins the pipeline's own editing session.
  # The new pipeline's session ended with the create.
  defp effect({:created_open, pipeline}, state, _tab, _ctx) do
    if state.session && Process.alive?(state.session.pid), do: ModalEditorNav.leave(state.session)

    state = %{
      state
      | pipeline: pipeline,
        new_document_id: nil,
        seed: nil,
        notice: nil,
        session: nil
    }

    {state,
     [
       {:rekey, key(state)},
       {:notify, :success, PipelineEditorHost.saved_message(:created, pipeline.tenant_id)}
     ]}
  end

  # Saved and closed: the save's warnings, if any, go in a warning beside
  # the success, the Save bar being gone with the tab.
  defp effect({:saved, action, warnings}, state, _tab, _ctx) do
    warning =
      case PipelineEditorHost.save_warnings_notice(warnings) do
        nil -> []
        notice -> [{:notify, :warning, notice}]
      end

    {state,
     [
       {:notify, :success,
        PipelineEditorHost.saved_message(action, Map.get(state.pipeline, :tenant_id))}
     ] ++ warning ++ [:close]}
  end

  defp effect({:discarded, message}, state, _tab, _ctx),
    do: {state, [{:notify, :success, message}, :close]}

  defp effect({:notify, level, message}, state, _tab, _ctx),
    do: {state, [{:notify, level, message}]}

  # The preview selector's choice: kept for the editor drawn again and for
  # a reload.
  defp effect({:preview, choice}, state, _tab, _ctx),
    do: {%{state | preview_choice: choice}, [:persist]}

  defp effect({:version_restored, true}, state, _tab, _ctx),
    do: {state, [{:notify, :success, "Version restored successfully"}]}

  defp effect({:version_restored, false}, state, _tab, _ctx),
    do: {state, [{:notify, :error, "Failed to restore version"}]}

  defp effect(:version_restore_refused, state, _tab, _ctx) do
    message = PipelineEditorHost.version_restore_refused_message(state.write_access)
    {state, [{:notify, :error, message}]}
  end

  @doc """
  The pipeline tabs among `tabs` whose `called_drafts` change, as `{key,
  state}`: for each, the drafts of the pipeline tabs in `drawn` (the keys
  drawn in a pane) of its tenant that its preview runs on the way out
  (`outer_ids`), or that its pipeline (as its draft or else as saved) or
  those wrappers reach through their calls (`Pipelines.CalledDrafts`). The
  saved pipelines a call finds are read once per tenant, and only when
  some tab has a draft to give.
  """
  @spec sync_called_drafts([map()], [String.t()]) :: [{String.t(), map()}]
  def sync_called_drafts(tabs, drawn) do
    mine = Enum.filter(tabs, &(&1.type == __MODULE__))

    drafts =
      for %{key: key, tenant_id: tenant_id, state: %{draft: %{} = draft, pipeline: %{id: id}}} <-
            mine,
          key in drawn,
          is_binary(id),
          reduce: %{} do
        acc -> Map.update(acc, tenant_id, %{id => draft}, &Map.put(&1, id, draft))
      end

    saved =
      Map.new(drafts, fn {tenant_id, _drafts} -> {tenant_id, CallTargets.pipelines(tenant_id)} end)

    for %{key: key, tenant_id: tenant_id, state: state} <- mine,
        called = called_drafts(state, Map.get(drafts, tenant_id, %{}), Map.get(saved, tenant_id)),
        called != state.called_drafts,
        do: {key, %{state | called_drafts: called}}
  end

  # Each as `%{name, pipeline, role}`: `:wrapper` for a pipeline the
  # preview runs on the way out (`outer_ids`, what `PreviewInputs` read off
  # the recorded exchange), `:call` for one reached through the calls of
  # the tab's pipeline or of those wrappers (as their drafts or as saved).
  defp called_drafts(%{pipeline: %{id: id}} = state, drafts, saved)
       when is_binary(id) and map_size(drafts) > 0 do
    caller = if state.draft, do: state.draft.pipeline, else: state.pipeline
    pipelines = Map.new(drafts, fn {draft_id, draft} -> {draft_id, draft.pipeline} end)
    wrapper_ids = Enum.reject(state.outer_ids, &(&1 == id))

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

  # The editor component's id: the pipeline's, or its draft's for a new one.
  defp editor_id(%{pipeline: %{id: id}}) when is_binary(id), do: id
  defp editor_id(%{new_document_id: "new:" <> uuid}), do: "new-" <> uuid

  @doc """
  The footer for this tab: the last save's warnings and Save (unless the
  editor only reads or watches), or the close question while it asks. The
  frame's Close is beside Save. Its ids, and the form Save submits, are its
  pane's (`Workbench.pane_id/2`, `Workbench.dom_prefix/1`).
  """
  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :integer, required: true

  @impl Workbench.Item
  def actions(assigns) do
    # Called as a function with a plain map (`WorkbenchLive`), not as a
    # component: no change tracking to keep.
    pane = assigns.pane

    assigns =
      Map.merge(assigns, %{
        id_prefix: Workbench.pane_id("wb-pipeline-editor", pane),
        warnings_id: Workbench.pane_id("wb-pipeline-save-warnings", pane),
        warning_id_prefix: Workbench.pane_id("wb-pipeline-save-warning", pane),
        form_id: Workbench.dom_prefix(pane) <> "pipeline-editor-form"
      })

    ~H"""
    <PipelineEditorHost.close_warning
      :if={@state.host.close_warning}
      id_prefix={@id_prefix}
      form_id={@form_id}
      saved={is_binary(@state.pipeline.id)}
      discard_target={"#pipeline-editor-component-#{editor_id(@state)}"}
      target={@target}
    />
    <PipelineEditorHost.save_bar
      :if={not @state.host.close_warning}
      id_prefix={@id_prefix}
      form_id={@form_id}
      warnings_id={@warnings_id}
      warning_id_prefix={@warning_id_prefix}
      warnings={PipelineEditorHost.save_warnings(@state.host, @state.pipeline)}
      can_save={@state.write_access == :granted and not @state.host.watching}
    />
    """
  end

  # ---- Component -------------------------------------------------------------

  # What the editor is given is assigned one by one: each changes rarely,
  # and the editor runs its preview again whenever it is given anything, so
  # a message that only changes the footer (dirty, watching) must not reach
  # it.
  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab, current_user: user} = assigns
    state = tab.state

    {:ok,
     socket
     |> assign(:key, tab.key)
     |> assign(:tenant_id, tab.tenant_id)
     |> assign(:current_user, user)
     |> assign(:pipeline, state.pipeline)
     |> assign(:editor_id, editor_id(state))
     |> assign(:new_document_id, state.new_document_id)
     |> assign(:read_only, not can_write?(state))
     |> assign(:exchange_id, state.exchange_id)
     |> assign(:preview_choice, state.preview_choice)
     |> assign(:reveal_step, state.reveal_step)
     |> assign(:notice, state.notice)
     |> assign(:called_drafts, state.called_drafts)
     |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={Workbench.item_dom_id(@key)} data-workbench-item={@key}>
      <.callout
        :if={@notice}
        id={@dom_prefix <> "wb-pipeline-editor-notice"}
        kind={:warning}
        class="mb-3"
      >
        {@notice}
      </.callout>
      <.live_component
        module={Editor}
        id={@editor_id}
        pipeline={@pipeline}
        tenant_id={@tenant_id}
        current_user={@current_user}
        read_only={@read_only}
        new_document_id={@new_document_id}
        preview_choice={@preview_choice}
        opened_from_exchange_id={@exchange_id}
        reveal_step={@reveal_step}
        host_tag={@key}
        called_drafts={@called_drafts}
        dom_prefix={@dom_prefix}
      />
    </div>
    """
  end

  # Keep editing: the question goes (`handle_info/3`).
  @impl Phoenix.LiveComponent
  def handle_event("close_editor_stay", _params, socket) do
    send(self(), {:pipeline_editor_stay, socket.assigns.key})
    {:noreply, socket}
  end

  # Close and keep the draft: the draft stays in the session (and on the
  # list's badge).
  def handle_event("close_editor_keep", _params, socket) do
    send(self(), {:workbench_close, socket.assigns.key})
    {:noreply, socket}
  end

  def handle_event(event, params, socket) do
    Logger.warning(
      "[#{@log}] Ignoring #{inspect(event)} (#{inspect(params)}): the Workbench's pipeline " <>
        "editor tab does not offer it"
    )

    {:noreply, socket}
  end
end
